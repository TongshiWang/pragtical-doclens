-- GUI integration; run using cold_start.ps1 with private copies of the Word fixture.
assert(USERDIR == os.getenv("DOCLENS_TEST_USERDIR"), "disposable USERDIR required")
assert(USERDIR:gsub("\\", "/"):find("/doclens%-"), "use a doclens-* temporary directory")
local core = require "core"
local config = require "core.config"
local case = assert(os.getenv("DOCLENS_TEST_COLD_CASE"))
config.plugins.ipc = false
config.plugins.workspace = false
config.plugins.plugin_manager = false
local warm = case ~= "warm_failure" and (case:match("^warm") ~= nil or case == "inactive")
config.plugins.doclens = { exact_backend = "word", auto_reload = false, warm_word_runtime = warm,
  preload_exact_in_reading = warm or case == "warm_failure" }
local log = assert(io.open(USERDIR .. "/cold-" .. case .. ".log", "w"))
log:setvbuf("no")
local function wait_for(check, label, timeout)
  local stop = system.get_time() + (timeout or 90)
  repeat
    if check() then return end
    coroutine.yield(.01)
  until system.get_time() > stop
  error("Timed out: " .. label)
end
local function wait(seconds)
  local stop = system.get_time() + seconds
  wait_for(function() return system.get_time() >= stop end, "clock", seconds + 2)
end
local backend = require "plugins.doclens.exact_backend"
local function run()
  local View = require "plugins.doclens.view"
  require "plugins.doclens"
  for _, name in ipairs({"show_exact_slice", "promote_exact_slice"}) do
    local method = View[name]
    View[name] = function(...)
      local ok, err = xpcall(method, debug.traceback, ...)
      if not ok then log:write(err, "\n"); error(err) end
    end
  end
  local path = assert(os.getenv("DOCLENS_TEST_COLD_DOCX"))
  local exact = case == "home" or case == "short" or case == "cancel"
  local prepare = backend.prepare_pdf
  local preload, warm_job, foreground, requests = nil, nil, nil, 0
  backend.prepare_pdf = function(path, opts, cb)
    local h = prepare(path, opts, cb)
    requests = requests + 1
    if opts.preload then preload, warm_job = h, opts.preload else foreground = h end
    return h
  end
  system.set_window_size(core.window, 1000, 780, 40, 40)
  local started = system.get_time()
  local render, slice_requests = backend.render_pages, 0
  backend.render_pages = function(pdf, input, opts, cb)
    if opts.preview_slice then slice_requests = slice_requests + 1 end
    return render(pdf, input, opts, cb)
  end
  local v = View(path, {mode = exact and "exact" or "reading", defer_load = case == "inactive"})
  local node = core.root_view:get_active_node_default()
  if case == "inactive" then
    local previous = node.active_view
    node:add_view(v)
    node:set_active_view(previous)
    assert(core.active_view ~= v and v:get_load_state() == "deferred")
    wait(1.8)
    assert(requests == 0 and v:get_load_state() == "deferred", "background restore started a load")
    v:dispose()
    return
  end
  node:add_view(v)
  local first, slice_first, slice_path, target, seen_slice, slice_image
  local draw, finish = renderer.draw_canvas, renderer.end_frame
  local painted, slice_painted
  renderer.draw_canvas = function(img, x, y, ...)
    if v.mode == "exact" then
      local bx, by, bw, bh = v:get_content_bounds()
      for _, p in ipairs(v.exact_pages) do
        if img == p.image or img == p.scaled_image then
          local _, _, w, h = v:exact_page_rect(p)
          if x < bx+bw and x+w > bx and y < by+bh and y+h > by then
            painted = true
            if v._exact_slice_only and p.index == v._exact_slice_only.target_page then
              slice_painted, slice_image = true, slice_image or p.image
            end
          end
          break
        end
      end
    end
    return draw(img, x, y, ...)
  end
  renderer.end_frame = function(...)
    finish(...)
    local now = system.get_time()
    if painted then first = first or now end
    if slice_painted then slice_first = slice_first or now end
    painted, slice_painted = false, false
  end
  if not exact then
    wait_for(function() return v.reading_ready and v.md_view:is_ready() end, "Reading layout")
    if case == "disabled" or case == "warm_failure" then
      wait(2.0)
      if case == "disabled" then
        assert(requests == 0, "disabled preloading started an export")
      else
        wait_for(function() return requests == 1 and not v._exact_preload_handle end, "silent failure", 15)
        wait(.4)
        assert(requests == 1 and backend.get_office_queue_stats().jobs_completed == 1, "failed preload retried")
      end
      assert(v:get_load_state() == "ready" and not v.error_message and not v.bg_rendering)
      v:dispose()
      return
    elseif case == "warm_close" or case == "warm_revision" or case == "warm_refresh" then
      wait_for(function() return preload and preload.owned_com_pid end, "preload owns Word", 20)
      config.plugins.doclens.preload_exact_in_reading = false
      if case == "warm_close" then v:dispose()
      elseif case == "warm_revision" then v:toggle_revisions()
      else v:reload(true) end
      assert(preload.cancelled, "preload was not cancelled")
      wait_for(function() return not backend.get_office_queue_stats().active end, "preload released Office", 20)
      assert(not v.error_message and not v._exact_preload_handle)
      v:dispose()
      return
    elseif case == "focus" or case == "find" then
      for _, h in ipairs(v:get_reading_heading_positions()) do
        if h.text:find("功能模块实现", 1, true) then target = h; break end
      end
      assert(target, "Reading heading not found")
      v.md_view.scroll.y, v.md_view.scroll.to.y = target.y, target.y
    elseif case == "warm" or case == "warm_join" or case == "warm_late" then
      wait_for(function() return backend.get_office_queue_stats().active end, "silent warm export")
      assert(not v.loading and not v.error_message)
      if case == "warm" then
        wait_for(function() return not v._exact_preload_handle end, "background cache and first tiles")
      elseif case == "warm_late" then
        wait_for(function() return warm_job and warm_job.published end, "background full PDF published")
      else
        wait_for(function() return preload and preload.owned_com_pid end, "private Word instance", 20)
      end
    end
    started = system.get_time()
    v:set_mode("exact")
    if case == "warm_join" or case == "warm_late" then
      assert(preload == foreground, "foreground replaced the in-flight job")
    end
  end
  local zoom, chosen_y
  local function slice_deleted()
    return not system.get_file_info(slice_path) and not system.get_file_info(slice_path .. ".pages")
      and not system.get_file_info(slice_path .. ".part.pdf")
  end
  if case == "short" or case == "warm" then
    wait_for(function() assert(not v.error_message, v.error_message); return first end, "first canvas")
    assert(not v._exact_slice_only and slice_requests == 0)
    if case == "short" then assert(#v.exact_pages == 3, "three-page threshold fixture")
    else assert(v.exact_cache_hit and (first-started)*1000 < 100, (first-started)*1000) end
  elseif case == "warm_late" then
    wait_for(function() return v.exact_ready end, "replayed full preview", 10)
    assert(slice_requests == 0 and v.active_export_handle and #v.exact_anchors == 0,
      "late join did not replay the already published PDF")
    wait_for(function() return first end, "late-joined first canvas", 10)
  else
    wait_for(function()
      assert(not v.error_message, v.error_message)
      seen_slice = v._exact_slice_only
      return seen_slice
    end, "slice", 45)
    slice_path = seen_slice.pdf_path
    assert(seen_slice.slice_from <= seen_slice.target_page and seen_slice.slice_to >= seen_slice.target_page)
    assert(seen_slice.target_page == (target and 5 or 1), "wrong focus page: " .. seen_slice.target_page)
    assert(v.current_page == seen_slice.target_page and not v.exact_text, "slice did not position before showing")
    if case == "find" then
      core.on_event("keypressed", "left ctrl", false)
      core.on_event("keypressed", "f", false)
      core.on_event("keyreleased", "left ctrl")
      assert(v.exact_text and v.exact_text.find.open and not v.exact_text.path)
      core.on_event("textinput", "系统")
    end
    wait_for(function() return slice_first end, "target slice painted", 10)
    if case == "focus" then
      v:zoom_in()
      v.scroll.y = v.scroll.y + 24
      v.scroll.to.y = v.scroll.y
      zoom, chosen_y = v.zoom_scale, v.scroll.y
    end
    if case == "cancel" then
      assert(v.active_export_handle and not v.exact_anchors[1])
      v:dispose()
      wait_for(function() return not backend.get_office_queue_stats().active and slice_deleted() end, "cancel + cleanup", 20)
      return
    end
  end
  wait_for(function() assert(not v.error_message, v.error_message); return v.exact_ready and not v._exact_slice_only end, "full preview")
  local full = system.get_time()
  if slice_first then
    assert(full > slice_first and v.exact_pages[seen_slice.target_page].image == slice_image, "slice canvas was dropped")
    if case ~= "find" then assert(v.current_page == seen_slice.target_page, "hot swap jumped pages") end
    if zoom then
      assert(v.zoom_mode == "fixed" and v.zoom_scale == zoom and math.abs(v.scroll.y - chosen_y) <= 1,
        "hot swap changed the user's scroll or zoom")
    end
    wait_for(slice_deleted, "slice PDF and rasters released", 10)
    log:write(("target=%d slice=%d-%d slice_first_present_ms=%.1f full_ready_ms=%.1f\n")
      :format(seen_slice.target_page, seen_slice.slice_from, seen_slice.slice_to, (slice_first-started)*1000, (full-started)*1000))
  end
  wait_for(function() return not v.active_export_handle end, "final anchors")
  if case ~= "short" then
    assert(#v.exact_pages == 19 and #v.exact_anchors == 26, "incomplete full metadata")
    assert(backend.get_office_queue_stats().jobs_completed == 1, "duplicated Word export")
    local ok, err = pcall(wait_for, function()
      if not v.exact_text then return false end
      if case == "find" then return v.exact_text.find.current end
      return v.exact_text:layer(v.current_page)
    end, "full text", 15)
    if not ok then
      log:write("text state: active=", tostring(core.active_view == v), " drawn=", tostring(v._exact_text_viewport_drawn),
        " presented=", tostring(v._exact_text_presented), " idle=", tostring(v._exact_text_idle_since),
        " bg=", tostring(v.bg_rendering), " due=", tostring(v.viewport_render_due),
        " viewport=", tostring(v.viewport_inflight), " hd due=", tostring(v.hd_rerender_due),
        " hd=", tostring(v.hd_rerender_inflight), " page=", tostring(v.current_page),
        " source=", tostring(v.exact_text and v.exact_text.backend), "\n")
      error(err)
    end
  end
  if first then log:write(("cache_hit=%s first_present_ms=%.1f\n"):format(tostring(v.exact_cache_hit), (first-started)*1000)) end
  v:dispose()
end
core.add_thread(function()
  local ok, err = xpcall(run, debug.traceback)
  backend.shutdown_worker()
  log:write(ok and ("PASS cold start " .. case) or tostring(err), "\n")
  log:close()
  os.exit(ok and 0 or 1)
end)
