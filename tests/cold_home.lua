-- Real GUI integration; launch from cold_home.ps1, never in the installed userdir.
assert(USERDIR == os.getenv("DOCLENS_TEST_USERDIR"), "disposable USERDIR required")
assert(USERDIR:gsub("\\", "/"):find("/doclens%-home%-test%-"), "use a doclens-home-test-* directory")
local core, config = require "core", require "core.config"
config.plugins.ipc, config.plugins.workspace, config.plugins.plugin_manager = false, false, false
config.plugins.doclens = {exact_backend = "word", auto_reload = false, preload_exact_in_reading = false}
local backend, View = require "plugins.doclens.exact_backend", require "plugins.doclens.view"
require "plugins.doclens"
local variant = assert(os.getenv("DOCLENS_HOME_GROUP"))
if variant == "READING_BASE" then config.plugins.doclens.warm_word_runtime = false end
local log = assert(io.open(USERDIR .. "/home.log", "w"))
log:setvbuf("no")
local function wait_for(predicate, label, seconds)
  local end_time = system.get_time() + (seconds or 45)
  repeat
    if predicate() then return end
    coroutine.yield(.01)
  until system.get_time() > end_time
  error("timed out: " .. label)
end
local function run()
  assert(type(backend.get_word_worker_stats) == "function", "private Word runtime telemetry missing")
  local path = assert(os.getenv("DOCLENS_HOME_DOCX"))
  local node = core.root_view:get_active_node_default()
  system.set_window_size(core.window, 1000, 780, 40, 40)
  if variant == "LIFECYCLE" then
    local original = node.active_view
    local deferred = View(path, {mode="reading", defer_load=true})
    node:add_view(deferred)
    node:set_active_view(original)
    local not_before = system.get_time() + 1.5
    wait_for(function() return system.get_time() >= not_before end, "inactive guard")
    assert(deferred:get_load_state() == "deferred" and not backend.get_word_worker_stats().running)
    node:set_active_view(deferred)
    core.redraw = true
    wait_for(function() return core.active_view == deferred end, "foreground focus")
    deferred:ensure_loaded()
    wait_for(function()
      assert(not deferred.error_message, deferred.error_message)
      return deferred.reading_ready and deferred._reading_drawn_gen == deferred.load_generation
    end, "draw after deferred tab activation")
    wait_for(function() return backend.get_word_worker_stats().ready end, "first Word runtime", 20)
    local start, pid = system.get_time(), backend.get_word_worker_stats().owned_pid
    local other = View(path, {mode="reading"})
    node:add_view(other)
    wait_for(function() return other._reading_drawn_gen == other.load_generation end, "second Reading frame")
    assert(backend.get_word_worker_stats().owned_pid == pid and not backend.get_office_queue_stats().active)
    wait_for(function() return not backend.get_word_worker_stats().running end, "idle eviction", 66)
    assert(system.get_time() - start >= 57, "Word did not remain idle for its expected lease")
    log:write(("LIFECYCLE same runtime PID, active-only warmup, idle exit %.1fs\n"):format(system.get_time()-start))
    local fresh = View(path, {mode="reading"})
    node:add_view(fresh)
    wait_for(function() return backend.get_word_worker_stats().ready end, "restart after idle", 20)
    assert(backend.get_word_worker_stats().owned_pid ~= pid)
    return
  end
  local v, t0, t5, t6, marks, first_reading, draw_in_frame, read_in_frame, actual
  local prepare, render = backend.prepare_pdf, backend.render_pages
  backend.prepare_pdf = function(p, opts, cb)
    local progress = opts.on_progress
    opts.profile = true
    opts.on_progress = function(ev)
      if ev.stage == "pdf_slice_published" and ev.profile then marks = ev.profile end
      if ev.stage == "word_runtime_fallback" then log:write("WORD FALLBACK: ", tostring(ev.error), "\n") end
      if progress then progress(ev) end
    end
    return prepare(p, opts, cb)
  end
  backend.render_pages = function(pdf, p, opts, cb)
    if opts.preview_slice then assert(#opts.pages == 1, "slice did not prioritize exactly one tile") end
    local on_page = opts.on_page
    opts.on_page = function(ev)
      if ev.page == 1 then t5 = t5 or system.get_time() end
      if on_page then return on_page(ev) end
    end
    return render(pdf, p, opts, cb)
  end
  local draw, finish, view_draw = renderer.draw_canvas, renderer.end_frame, View.draw
  View.draw = function(self)
    view_draw(self)
    if self == v and self.mode == "reading" and self.reading_ready and self.md_view:is_ready()
        and core.active_view == self and self.size.y > 0 then
      if not first_reading then assert(not backend.get_word_worker_stats().running, "Word started before Reading frame") end
      read_in_frame = true
    end
  end
  renderer.draw_canvas = function(img, x, y, ...)
    local page = v and v.mode == "exact" and v.exact_pages[1]
    if page and (page.image == img or page.scaled_image == img) then
      local bx, by, bw, bh = v:get_content_bounds()
      local _, _, w, h = v:exact_page_rect(page)
      if x < bx+bw and x+w > bx and y < by+bh and y+h > by then
        draw_in_frame = v._exact_slice_only and (v._exact_slice_only.cached_home and "home_cache" or "slice")
          or (v.exact_cache_hit and "full_cache" or "full")
      end
    end
    return draw(img,x,y,...)
  end
  renderer.end_frame = function(...)
    finish(...)
    local now = system.get_time()
    if draw_in_frame and not t6 then t6, actual = now, draw_in_frame end
    if read_in_frame then first_reading = first_reading or now end
    draw_in_frame, read_in_frame = false, false
  end
  local reading_start = system.get_time()
  if variant == "A" or variant == "READING_BASE" or variant == "READING_ON" then
    v = View(path, {mode = "reading"})
    node:add_view(v)
    wait_for(function() return first_reading end, "painted Reading")
    if variant ~= "A" then
      log:write(("SAMPLE %s %.1f\n"):format(variant, (first_reading-reading_start)*1000))
      v:dispose()
      return
    end
    wait_for(function() return backend.get_word_worker_stats().ready end, "warm private Word", 20)
    assert(backend.get_word_worker_stats().owned_pid > 0)
    assert(not backend.get_office_queue_stats().active, "runtime-only warmup opened a document")
    log:write(("READING %.1f\n"):format((first_reading-reading_start)*1000))
    t0 = system.get_time()
    v:set_mode("exact")
  else
    assert(not backend.get_word_worker_stats().running, "not a fresh host")
    t0 = system.get_time()
    v = View(path, {mode = "exact"})
    node:add_view(v)
  end
  wait_for(function() assert(not v.error_message, v.error_message); return t6 end, "presented page 1")
  if variant ~= "SEED" then
    wait_for(function() assert(not v.error_message, v.error_message); return not v.active_export_handle end, "full export")
  end
  local expected = ({A="slice", B="slice", SEED="slice", HOME="home_cache", FULL="full_cache"})[variant]
  assert(actual == expected, "expected " .. expected .. ", drew " .. tostring(actual))
  local total = (t6-t0)*1000
  if variant == "A" or variant == "B" then
    assert(marks and t5, "missing Word profile or page-1 raster event")
    assert((variant == "A") == (marks.warm == true), "wrong Word runtime path")
    local ts = {t0}
    for _, k in ipairs({"t1", "t2", "t3", "t4"}) do ts[#ts+1] = assert(tonumber(marks[k])) / 1000 end
    ts[#ts+1], ts[#ts+2] = t5, t6
    local d = {}
    for i=1,6 do
      d[i] = (ts[i+1]-ts[i])*1000
      assert(d[i] >= -1, "profile is not monotonic at phase " .. i)
    end
    log:write(("SAMPLE %s %.1f %.1f %.1f %.1f %.1f %.1f %.1f\n"):format(variant,total,table.unpack(d)))
  else
    log:write(("SAMPLE %s %.1f\n"):format(variant,total))
  end
  local home_pdf = backend.cache_dir_for(path) .. PATHSEP .. "preview_home_word.pdf"
  local home_meta = backend.cache_dir_for(path) .. PATHSEP .. "preview_home_word_meta.json"
  if variant == "SEED" then
    assert(v.active_export_handle, "full PDF completed before the cancellation test")
    assert(system.get_file_info(home_pdf) and system.get_file_info(home_meta), "home preview not durable when drawn")
    v:dispose()
    wait_for(function() return not backend.get_office_queue_stats().active end, "cancelled seed export", 20)
  else
    assert(#v.exact_pages == 19 and #v.exact_anchors == 26, "sample must have 19 pages and 26 anchors")
    if variant == "HOME" or variant == "FULL" then
      wait_for(function() return not system.get_file_info(home_pdf) and not system.get_file_info(home_meta) end,
        "redundant home cache removed after v3", 8)
    end
    v:dispose()
  end
end
core.add_thread(function()
  local ok, err = xpcall(run, debug.traceback)
  if variant ~= "LIFECYCLE" or not ok then backend.shutdown_worker() end
  log:write(ok and "PASS\n" or (tostring(err) .. "\n"))
  log:close()
  if ok and variant == "LIFECYCLE" then
    core.exit(function()
      assert(not backend.get_word_worker_stats().running, "shutdown hook did not stop Word")
      os.exit(0)
    end, true)
  else
    os.exit(ok and 0 or 1)
  end
end)
