-- Real GUI integration; launch from cold_home.ps1, never in the installed userdir.
assert(USERDIR == os.getenv("DOCLENS_TEST_USERDIR"), "disposable USERDIR required")
assert(USERDIR:gsub("\\", "/"):find("/doclens%-home%-test%-"), "use a doclens-home-test-* directory")
local core, config = require "core", require "core.config"
config.plugins.ipc, config.plugins.workspace, config.plugins.plugin_manager = false, false, false
local variant = assert(os.getenv("DOCLENS_HOME_GROUP"))
local warm = ({A=true, D15=true, D30=true, READING_ON=true, LIFECYCLE=true, HOT=true})[variant] == true
local durable = ({SEED=true, HOME=true, FULL=true})[variant] == true
config.plugins.doclens = {exact_backend = "word", auto_reload = false}
local backend, View = require "plugins.doclens.exact_backend", require "plugins.doclens.view"
require "plugins.doclens"
local cfg = config.plugins.doclens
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
local probe = os.getenv("DOCLENS_RESOURCE_PROBE") == "1"
local function resource(stage)
  if not probe then return end
  local word, pdf = backend.get_word_worker_stats(), backend.get_worker_stats()
  log:write(("RESOURCE %s %.6f %d %d %d\n"):format(stage, system.get_time(),
    word.pid or 0, word.owned_pid or 0, pdf.pid or 0))
end
local function hold(seconds)
  local deadline = system.get_time() + seconds
  wait_for(function() return system.get_time() >= deadline end, "resource observation")
end
local function run()
  assert(cfg.warm_word_runtime == false and cfg.preload_exact_in_reading == false
    and cfg.persist_home_preview_cache == false and cfg.exact_text_layer == true, "unexpected stock defaults")
  cfg.warm_word_runtime = warm
  cfg.preload_exact_in_reading = variant == "HOT"
  cfg.persist_home_preview_cache = durable
  cfg.exact_text_layer = variant ~= "VISUAL"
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
    wait_for(function()
      local word = backend.get_word_worker_stats()
      assert(not word.last_start_error, word.last_start_error)
      return word.ready
    end, "first Word runtime", 20)
    local start, pid = system.get_time(), backend.get_word_worker_stats().owned_pid
    local contender = assert(process.start({"powershell.exe", "-NoProfile", "-NonInteractive", "-STA",
      "-ExecutionPolicy", "Bypass", "-File", USERDIR .. "/plugins/doclens/helpers/win_word_worker.ps1",
      "-StopFile", USERDIR .. "/contender.stop", "-RuntimeCacheDir", USERDIR .. "/cache/doclens"},
      {stdin=process.REDIRECT_PIPE, stdout=process.REDIRECT_PIPE, stderr=process.REDIRECT_DISCARD}))
    local event = require("core.json").decode(assert(contender.stdout:read("line", {timeout=6, scan=.01})))
    assert(event.event == "leased" and contender:wait(2000) == 0, "second worker bypassed the session lease")
    log:write("LIFECYCLE session mutex rejected a competing helper\n")
    local other = View(path, {mode="reading"})
    node:add_view(other)
    wait_for(function() return other._reading_drawn_gen == other.load_generation end, "second Reading frame")
    assert(backend.get_word_worker_stats().owned_pid == pid and not backend.get_office_queue_stats().active)
    local converted, conversion_pid
    backend.convert_doc_to_docx(path, {backend="word", force=true, on_progress=function(ev)
      conversion_pid = ev.owned_com_pid or conversion_pid
    end}, function(out, err) assert(out, err); converted = out end)
    wait_for(function() return converted end, "legacy reading conversion")
    assert(conversion_pid == pid, "Reading conversion started a second private Word")
    log:write("LIFECYCLE Reading conversion reused the same private PID\n")
    assert(core.root_view:close_view(deferred))
    assert(core.root_view:close_view(other))
    local closing = system.get_time()
    wait_for(function() return system.get_time()-closing >= 1 end, "last-tab grace")
    assert(backend.get_word_worker_stats().owned_pid == pid, "no last-tab grace")
    local reopened = View(path, {mode="reading"})
    node:add_view(reopened)
    wait_for(function() return system.get_time()-closing >= 5 end, "reopen cancels eviction")
    assert(backend.get_word_worker_stats().owned_pid == pid, "reopen changed private PID")
    assert(core.root_view:close_view(reopened))
    closing = system.get_time()
    wait_for(function() return not backend.get_word_worker_stats().running end, "last-tab eviction", 9)
    assert(system.get_time()-closing >= 3, "last-tab grace shorter than expected")
    log:write(("LIFECYCLE last-tab exit %.1fs; grace and reopen retained same PID\n"):format(system.get_time()-closing))
    local fresh = View(path, {mode="reading"})
    node:add_view(fresh)
    wait_for(function() return backend.get_word_worker_stats().ready end, "restart after last tab", 20)
    start, pid = system.get_time(), backend.get_word_worker_stats().owned_pid
    wait_for(function() return not backend.get_word_worker_stats().running end, "idle eviction", 66)
    assert(system.get_time()-start >= 57, "Word did not remain idle for its expected lease")
    log:write(("LIFECYCLE active-only prewarm, idle exit %.1fs\n"):format(system.get_time()-start))
    local exit_view = View(path, {mode="reading"})
    node:add_view(exit_view)
    wait_for(function() return backend.get_word_worker_stats().ready end, "restart after idle", 20)
    assert(backend.get_word_worker_stats().owned_pid ~= pid)
    return
  end
  local v, t0, t5, t6, marks, first_reading, draw_in_frame, read_in_frame, actual
  local preview_profile, owned_word
  local prepare, render = backend.prepare_pdf, backend.render_pages
  backend.prepare_pdf = function(p, opts, cb)
    local progress = opts.on_progress
    local preview = opts.on_preview
    if variant == "S" then opts.preview_scale = nil end
    if variant == "X" then opts.word_runtime = false end
    if preview then
      opts.on_preview = function(meta)
        if meta.slice_from and not meta.cached_home then
          preview_profile = meta.preview_profile
          assert((variant ~= "S") == (meta.combined_preview == true), "wrong WinRT preview path")
        end
        return preview(meta)
      end
    end
    opts.profile = true
    opts.on_progress = function(ev)
      if ev.stage == "pdf_slice_published" and ev.profile then marks = ev.profile end
      if ev.stage == "exporting_pdf" and ev.owned_com_pid then owned_word = ev.owned_com_pid end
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
      if not first_reading then
        local running = backend.get_word_worker_stats().running
        if variant == "READING_BASE" then assert(not running, "Word started with prewarm disabled") end
        if variant == "READING_ON" then log:write("READING prewarm before draw=", tostring(running), "\n") end
      end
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
  if probe then hold(.5); resource("empty") end
  local reading_start = system.get_time()
  local reading_dwell = ({D15=1.5, D30=3})[variant]
  if variant == "A" or reading_dwell or variant == "READING_BASE" or variant == "READING_ON"
      or variant == "B" or variant == "VISUAL" or variant == "HOT" then
    v = View(path, {mode = "reading"})
    node:add_view(v)
    wait_for(function() return first_reading end, "painted Reading")
    resource("reading_first_frame")
    if variant == "READING_BASE" or variant == "READING_ON" then
      log:write(("SAMPLE %s %.1f\n"):format(variant, (first_reading-reading_start)*1000))
      v:dispose()
      return
    end
    if reading_dwell then
      wait_for(function() return system.get_time() - first_reading >= reading_dwell end, "user dwell")
      local word = backend.get_word_worker_stats()
      log:write(("DWELL %s %dms private_running=%s ready=%s\n"):format(variant,
        math.floor((system.get_time()-first_reading)*1000), tostring(word.running), tostring(word.ready)))
    elseif variant == "HOT" then
      wait_for(function() return v._exact_preload_attempt and not v._exact_preload_handle
        and not v._exact_preload_render_handle and backend.get_worker_stats().running end, "hot preload")
    elseif warm then
      wait_for(function() return backend.get_word_worker_stats().ready end, "warm private Word", 20)
      assert(backend.get_word_worker_stats().owned_pid > 0)
    else
      local until_time = system.get_time() + 2
      wait_for(function()
        assert(not backend.get_word_worker_stats().running and not backend.get_worker_stats().running
          and not backend.get_office_queue_stats().active and not v._exact_preload_attempt, "Reading started a helper")
        return system.get_time() >= until_time
      end, "lightweight Reading dwell")
    end
    assert(not backend.get_office_queue_stats().active, "Reading left Office export in flight")
    if probe then hold(.25); resource("reading_ready") end
    log:write(("READING %.1f\n"):format((first_reading-reading_start)*1000))
    resource("exact_request")
    t0 = system.get_time()
    v:set_mode("exact")
  else
    assert(not backend.get_word_worker_stats().running, "not a fresh host")
    t0 = system.get_time()
    v = View(path, {mode = "exact"})
    node:add_view(v)
  end
  wait_for(function() assert(not v.error_message, v.error_message); return t6 end, "presented page 1")
  resource("exact_first_frame")
  local home_pdf = backend.cache_dir_for(path) .. PATHSEP .. "preview_home_word.pdf"
  local home_meta = backend.cache_dir_for(path) .. PATHSEP .. "preview_home_word_meta.json"
  if not durable then
    assert(not system.get_file_info(home_pdf) and not system.get_file_info(home_meta), "wrote opt-in home cache")
  end
  if variant ~= "SEED" then
    wait_for(function() assert(not v.error_message, v.error_message); return not v.active_export_handle end, "full export")
    resource("full_done")
  end
  local expected = ({A="slice", B="slice", X="slice", S="slice", D15="slice", D30="slice", SEED="slice", HOME="home_cache", FULL="full_cache", VISUAL="slice", HOT="full_cache"})[variant]
  assert(actual == expected, "expected " .. expected .. ", drew " .. tostring(actual))
  local total = (t6-t0)*1000
  if variant == "A" or variant == "B" or variant == "X" or variant == "S" or reading_dwell then
    assert(marks and t5, "missing Word profile or page-1 raster event")
    if not reading_dwell then
      assert((variant ~= "X") == (marks.warm == true), "wrong Word runtime path")
    end
    local sub = marks.startup or {}
    local function delta(a, b) return tonumber(a) and tonumber(b) and (tonumber(b) - tonumber(a)) or nil end
    local detail = {
      T0_to_PS = delta(t0 * 1000, sub.ps_entry),
      PS_Library = delta(sub.ps_entry, sub.library_ready),
      Assembly_Load = tonumber(sub.assembly and sub.assembly.load_ms),
      Assembly_CacheTotal = tonumber(sub.assembly and sub.assembly.elapsed_ms),
      PS_to_Activator = delta(sub.ps_entry, sub.bind_start),
      Word_Spawn = delta(sub.spawn_start or sub.bind_start, sub.spawn_end),
      Word_Bind = delta(sub.spawn_end or sub.bind_start, sub.bind_end),
      Word_Init = delta(sub.bind_end, sub.init_end or marks.t1),
      ready_to_T1 = delta(sub.init_end, marks.t1),
      cover_xml = tonumber(marks.cover_xml_ms),
      cover_com = tonumber(marks.cover_com_ms),
    }
    if variant == "B" then
      assert(type(owned_word) == "number" and owned_word > 0, "cold Exact did not use private Word")
      wait_for(function() return not backend.get_word_worker_stats().running end, "transient Word exit", 2)
    end
    if preview_profile then
      local pdf = preview_profile.worker or {}
      detail.WinRT_ready_before_T4 = delta(pdf.ready, marks.t4)
      detail.WinRT_worker_setup = delta(pdf.entry, pdf.ready)
      detail.WinRT_dispatch_from_T4 = delta(marks.t4, pdf.received)
      detail.WinRT_load = tonumber(preview_profile.load_ms)
      detail.WinRT_inspect = tonumber(preview_profile.inspect_ms)
      detail.WinRT_render = tonumber(preview_profile.render_ms)
    end
    local fields = {}
    for key, value in pairs(detail) do fields[#fields+1] = ("%s=%.2f"):format(key, value) end
    table.sort(fields)
    log:write("DETAIL ", variant, " ", table.concat(fields, " "), "\n")
    if sub.assembly then log:write("ASSEMBLY ", variant, " hit=", tostring(sub.assembly.hit), "\n") end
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
    if probe then hold(1); resource("full_plus_1s") end
    if variant == "VISUAL" then
      assert(not v:ensure_exact_text(), "visual-only view created a text layer")
      local message, real_log = nil, core.log
      core.log = function(s, ...) message = s; return real_log(s, ...) end
      core.on_event("keypressed", "left ctrl", false)
      core.on_event("keypressed", "f", false)
      core.on_event("keyreleased", "left ctrl")
      core.log = real_log
      assert(message and message:find("disabled in DocLens settings", 1, true), "missing Ctrl+F feedback")
      local x, y, w, h = v:get_content_bounds()
      assert(v:on_mouse_pressed("left", x+w*.25, y+h*.25, 1) and v._pan_button == "left", "no visual panning")
      v:on_mouse_released("left", x+w*.25, y+h*.25)
      assert(not v.exact_text and not package.loaded["plugins.doclens.pdf_text"], "visual-only view loaded an extractor")
      for _, name in ipairs(system.list_dir(backend.cache_dir_for(path)) or {}) do
        assert(not name:match("^pdf%-text%-"), "visual-only view wrote text cache")
      end
    end
    assert(core.root_view:close_view(v))
    local close = system.get_time()
    resource("closed")
    if variant == "B" or variant == "HOT" or variant == "VISUAL" then
      wait_for(function() return not backend.get_worker_stats().running and not backend.get_word_worker_stats().running end,
        "last-tab PDF and Word exit", 5)
      log:write(("LIFECYCLE %s worker exit after close %.2fs\n"):format(variant, system.get_time()-close))
    end
    if probe then
      wait_for(function() return system.get_time() - close >= 5.1 end, "5s post-close sample")
      resource("after_close")
    end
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
