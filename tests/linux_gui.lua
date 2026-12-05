-- Real Linux window smoke/lifecycle tests, loaded from an isolated init.lua.
assert(PLATFORM == "Linux" and os.getenv("DOCLENS_TEST_USERDIR") == USERDIR)
local core = require "core"
local cfg = require "core.config"
cfg.plugins.ipc, cfg.plugins.workspace, cfg.plugins.plugin_manager = false, false, false
local case = assert(os.getenv("DOCLENS_LINUX_GUI_CASE"))
if case == "preload" then
  cfg.plugins.doclens = {preload_exact_in_reading=true, warm_word_runtime=true, exact_text_layer=false}
end
local log = assert(io.open(USERDIR .. "/linux-gui.log", "w")); log:setvbuf("no")

local function wait_for(fn, seconds, label)
  local deadline = system.get_time() + seconds
  repeat
    if fn() then return end
    coroutine.yield(.005)
  until system.get_time() >= deadline
  error("timeout: " .. label)
end

local function run()
  local View = require("plugins.doclens").View
  local backend = require "plugins.doclens.exact_backend"
  local fs = require "plugins.doclens.fullscreen"
  local text = require "plugins.doclens.pdf_text"
  local common = require "core.common"
  local project = assert(os.getenv("DOCLENS_LINUX_PROJECT"))
  local config = cfg.plugins.doclens
  local procs, launches, opens = {}, 0, 0
  local start, open = process.start, text.open
  process.start = function(args, ...)
    local proc, err = start(args, ...)
    local exe = common.basename(args[1])
    if proc and (exe == "soffice" or exe == "libreoffice" or
        (args[2] == "-I" and (args[3] or ""):match("/lo_toc_export%.py$"))) then
      launches = launches + 1
      procs[#procs+1] = proc
    end
    return proc, err
  end
  text.open = function(...) opens = opens+1; return open(...) end
  local function add(name, mode)
    local view = View(project .. "/" .. name, {mode=mode})
    local node = core.root_view:get_active_node_default()
    node:add_view(view); node:set_active_view(view)
    return view
  end
  local function reading(v)
    wait_for(function()
      assert(not v.error_message, v.error_message)
      return v.reading_ready and v._reading_drawn_gen == v.load_generation
    end, 25, "presented Reading page")
  end
  local function close(v)
    assert(core.root_view:close_view(v) and v._disposed)
  end
  local function retire()
    wait_for(function()
      for _, p in ipairs(procs) do if p:wait(0) == nil then return end end
      return backend.retire_idle_workers()
    end, 10, "all owned Office processes retired")
  end
  if case == "defaults" then
    assert(config.preload_exact_in_reading == false and config.warm_word_runtime == false
      and config.persist_home_preview_cache == false and config.exact_text_layer == true)
    local v = add("中文 样本.docx", "reading"); reading(v)
    coroutine.yield(1.6)
    assert(launches == 0, "default Reading launched an Office process")
    assert(not backend.warm_word_runtime(v.path, "auto"))
    close(v)
    v = add("中文 幻灯片.pptx", "reading"); reading(v); close(v)
    v = add("~$锁文件.docx", "reading")
    wait_for(function() return v.error_message end, 5, "lock warning")
    assert(v.error_message:find("~$", 1, true))
    close(v); retire()
    backend.shutdown_worker()
    log:write("PASS default Reading: UTF-8 DOCX/PPTX, ~$ lock, zero Office launches\n")
    return
  end
  assert(case == "preload")
  local v = add("中文 样本.docx", "reading"); reading(v)
  local started = system.get_time()
  wait_for(function()
    return v._exact_preload_attempt and not v._exact_preload_handle and not v._exact_preload_render_handle
  end, 45, "background export and raster completed")
  assert(launches > 0)
  local after_preload = launches
  v:set_mode("exact")
  wait_for(function()
    assert(not v.error_message, v.error_message)
    return v.exact_ready and v.exact_pages[1] and (v.exact_pages[1].image or v.exact_pages[1].scaled_image)
  end, 30, "Exact canvas")
  assert(v.exact_cache_hit and launches == after_preload and #v.exact_anchors == 26)
  log:write(("PASS opt-in preload, Exact cache hit with 26 anchors, %.0f ms\n"):format((system.get_time()-started)*1000))
  local win = core.window
  local original = system.get_window_mode(win)
  local w, h, x, y = system.get_window_size(win)
  log:write(("X11 before fullscreen: %s %dx%d at %d,%d\n"):format(original,w,h,x,y))
  assert(fs.toggle(v))
  wait_for(function() return system.get_window_mode(win) == "fullscreen" end, 8, "native fullscreen")
  coroutine.yield(.3)
  local fw, fh = win:get_size()
  assert(fs.is_active(v) and v.size.x == fw and v.size.y == fh)
  assert(fs.toggle(v))
  wait_for(function() return system.get_window_mode(win) == original end, 8, "native restore")
  coroutine.yield(.4)
  local rw, rh, rx, ry = system.get_window_size(win)
  log:write(("X11 after fullscreen: %s %dx%d at %d,%d\n"):format(system.get_window_mode(win),rw,rh,rx,ry))
  assert(not fs.is_active(v) and (original ~= "normal" or (rw == w and rh == h)),
    ("window geometry not restored: %dx%d, expected %dx%d"):format(rw,rh,w,h))
  log:write(("PASS native fullscreen %dx%d -> %s %dx%d\n"):format(fw, fh, original, rw, rh))
  assert(opens == 0 and not v.exact_text)
  close(v); retire()
  log:write("PASS exact_text_layer=false with rendered canvas: zero extractor opens\n")
  v = add("中文 取消.docx", "reading"); reading(v)
  wait_for(function() return launches > after_preload end, 15, "live Office process")
  assert(procs[#procs]:wait(0) == nil, "cancel must target an active export")
  close(v); retire(); backend.shutdown_worker()
  log:write("PASS live preload cancellation and last-tab close\n")
end

core.add_thread(function()
  local ok, err = xpcall(run, debug.traceback)
  if not ok then log:write(tostring(err), "\n") end
  log:close()
  os.exit(ok and 0 or 1)
end)
