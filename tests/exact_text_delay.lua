-- Load from init.lua in a disposable Pragtical GUI. Set DOCLENS_TEST_DELAY_DOCX
-- to a private fixture, DOCLENS_TEST_DELAY_CASE to cold, hot, motion, find,
-- find_early or select.
assert(os.getenv("DOCLENS_TEST_USERDIR") == USERDIR, "disposable DOCLENS_TEST_USERDIR required")
assert(USERDIR:gsub("\\", "/"):find("/doclens%-"), "use a doclens-* temporary directory")
local core = require "core"
local config = require "core.config"
config.plugins.ipc = false
config.plugins.workspace = false
config.plugins.plugin_manager = false
local windows = PLATFORM == "Windows"
config.plugins.doclens = { exact_backend = windows and "word" or "libreoffice", auto_reload = false }
local docx = assert(os.getenv("DOCLENS_TEST_DELAY_DOCX"))
local case = assert(os.getenv("DOCLENS_TEST_DELAY_CASE"))
local profile_only = os.getenv("DOCLENS_TEST_DELAY_PROFILE_ONLY") == "1"
local log = assert(io.open(USERDIR .. "/text-delay-" .. case .. ".log", "w"))
log:setvbuf("no")
local function ms(start, stop) return (stop - start) * 1000 end
local function pump_until(check, timeout, label)
  local deadline = system.get_time() + timeout
  repeat
    if check() then return end
    coroutine.yield(0.005)
  until system.get_time() >= deadline
  assert(check(), "timeout: " .. label)
end

local function run()
  local View = require "plugins.doclens.view"
  local pdf = require "plugins.doclens.pdf_text"
  require "plugins.doclens"
  local v, painted, started, first_frame, open_at, first_text_at
  local opens, pages, pre_opens, pre_pages = 0, 0, 0, 0
  local draw, end_frame, open = renderer.draw_canvas, renderer.end_frame, pdf.open
  renderer.draw_canvas = function(...)
    local canvas, x, y = ...
    if v then
      local bx, by, bw, bh = v:get_content_bounds()
      for _, p in ipairs(v.exact_pages) do
        if canvas == p.scaled_image or canvas == p.image then
          local _, _, w, h = v:exact_page_rect(p)
          if x < bx+bw and x+w > bx and y < by+bh and y+h > by then painted = true end
          break
        end
      end
    end
    return draw(...)
  end
  renderer.end_frame = function(...)
    end_frame(...)
    if painted and not first_frame then first_frame = system.get_time() end
    painted = false
  end
  pdf.open = function(...)
    opens = opens + 1
    open_at = open_at or system.get_time()
    if not first_frame then pre_opens = pre_opens + 1 end
    local ctx = open(...)
    local page = ctx.page
    ctx.page = function(self, index)
      pages = pages + 1
      if not first_frame then pre_pages = pre_pages + 1 end
      local result, err = page(self, index)
      if result and not first_text_at then first_text_at = system.get_time() end
      return result, err
    end
    return ctx
  end
  system.set_window_size(core.window, 1000, 780, 40, 40)
  started = system.get_time()
  v = View(docx, { mode = "exact" })
  core.root_view:get_active_node_default():add_view(v)
  local requested, interaction_done
  local function request_find()
    requested = system.get_time()
    core.on_event("keypressed", "left ctrl", false)
    core.on_event("keypressed", "f", false)
    core.on_event("keyreleased", "left ctrl")
    assert(v.exact_text and v.exact_text.find.open, "Ctrl+F did not open search")
    core.on_event("textinput", "系统")
  end
  if case == "find_early" then request_find() end
  pump_until(function() assert(not v.error_message, v.error_message); return first_frame end, 100, "first real canvas")
  log:write(("%s cache_hit=%s first_present_ms=%.1f pre_present_pdfium_open=%d pre_present_page=%d\n")
    :format(case, tostring(v.exact_cache_hit), ms(started, first_frame), pre_opens, pre_pages))
  if case == "cold" then
    assert(not v.exact_cache_hit, "cold must export the document")
    if not profile_only and windows then
      assert(v.active_export_handle and #v.exact_anchors == 0, "Word preview waited for anchors/cleanup")
      local first_page = v.exact_pages[1]
      pump_until(function() return not v.active_export_handle end, 30, "Word final metadata")
      assert(#v.exact_anchors == 26 and v.exact_pages[1] == first_page,
        "final Word anchors must arrive without rebuilding the preview")
      log:write(("word_final_after_present_ms=%.1f\n"):format(ms(first_frame, system.get_time())))
    elseif not windows then
      assert(#v.exact_anchors == 26, "cold LibreOffice export must include all UNO anchors")
    end
  else assert(v.exact_cache_hit, "hot must reuse the document export") end
  if not profile_only then assert(pre_opens == 0 and pre_pages == 0, "text ran before first presented canvas") end

  if case == "find" or case == "find_early" then
    if not requested then request_find() end
    pump_until(function() return open_at end, 2, "search wakes native source")
    assert(ms(math.max(first_frame, requested), open_at) < 300, "search waited for idle debounce")
    pump_until(function() return #v.exact_text.find.results > 0 end, 10, "real Chinese search hit")
  elseif case == "select" then
    local x, y, w, h = v:exact_page_rect(v.exact_pages[1])
    local _, _, _, bh = v:get_content_bounds()
    requested = system.get_time()
    assert(v:on_mouse_pressed("left", x+w*.5, y+math.min(h, bh)*.3, 1))
    v:on_mouse_released("left")
    pump_until(function() return open_at end, 2, "select wakes native source")
    assert(ms(requested, open_at) < 300, "selection waited for idle debounce")
  elseif case == "motion" and not profile_only then
    -- Test the initial no-text interval with real canvases and input handling.
    v:zoom_in()
    assert(v.zoom_mode == "fixed" and v.exact_pages[1].target_w > 0)
    local x, y, w, h = v:get_content_bounds()
    assert(v:on_mouse_pressed("middle", x+w*.5, y+h*.5, 1))
    local until_time = system.get_time() + .45
    repeat
      local old_y = v.scroll.y
      v:on_mouse_moved(x+w*.5, y+h*.5-8, 0, -8)
      assert(v.scroll.y >= old_y and v._pan_button == "middle", "pan stopped before text startup")
      assert(not open_at, "passive startup while dragging")
      core.redraw = true
      coroutine.yield(.02)
    until system.get_time() >= until_time
    v:on_mouse_released("middle")
    v:on_mouse_wheel(1, 0)
    interaction_done = system.get_time()
  end
  pump_until(function() return first_text_at and v.exact_text and v.exact_text:layer(v.current_page or 1) end,
    15, "first async text layer")
  assert(opens == 1 and pages > 0 and v.exact_text.backend == "pdfium", "unexpected extractor")
  if not profile_only and (case == "cold" or case == "hot" or case == "motion") then
    assert(ms(interaction_done or first_frame, open_at) >= 330, "passive startup skipped idle debounce")
  end
  log:write(("open_after_present_ms=%.1f text_after_present_ms=%.1f\n")
    :format(ms(first_frame, open_at), ms(first_frame, first_text_at)))
  if requested then log:write(("input_to_open_ms=%.1f\n"):format(ms(requested, open_at))) end
  v:dispose()
  renderer.draw_canvas, renderer.end_frame, pdf.open = draw, end_frame, open
  log:write("PASS exact text delay ", case, "\n")
end

core.add_thread(function()
  local ok, err = xpcall(run, debug.traceback)
  if not ok then log:write(tostring(err), "\n") end
  log:close()
  os.exit(ok and 0 or 1)
end)
