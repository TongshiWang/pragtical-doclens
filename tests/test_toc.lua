-- Run via test_toc.py in a fresh disposable Pragtical portable install.
io.stdout:setvbuf("no")
assert(os.getenv("DOCLENS_TEST_USERDIR") == USERDIR, "not a disposable USERDIR")
local core = require "core"
local backend = require "plugins.doclens.exact_backend"
local json = require "core.json"
local path = assert(os.getenv("DOCLENS_TOC_INPUT"))
local engine = assert(os.getenv("DOCLENS_TOC_ENGINE"))
assert(engine == "word" or engine == "libreoffice", "never launch WPS via this test")
local check_stale = os.getenv("DOCLENS_TOC_STALE") == "1"
if check_stale then
  local meta_path = backend.cache_dir_for(path) .. PATHSEP .. "pdf_meta.json"
  local f = assert(io.open(meta_path, "rb"))
  local old = json.decode(f:read("*a")); f:close()
  if PLATFORM == "Linux" then
    old.unix_layout_version, old.anchors, old.export_mode = nil, nil, nil
  else
    old.schema_version, old.anchors = 2, {}
  end
  f = assert(io.open(meta_path, "wb"))
  assert(f:write(json.encode(old))); f:close()
end
local completed, exit_code, exported = false, 1, nil
local options = { backend = engine, force = not check_stale }
local repaired_preview = false
if os.getenv("DOCLENS_TOC_FIRST") == "1" and engine == "word" then
  options.focus = {home=true}
  options.on_preview = function(meta)
    if meta.slice_from then
      repaired_preview = meta.slice_from == 1 and meta.target_page == 1 and not meta.provisional
      if meta.drawn then meta.drawn() end
    end
  end
end
backend.prepare_pdf(path, options, function(meta, err)
  if not meta then io.stderr:write(tostring(err), "\n")
  elseif meta.backend ~= engine then io.stderr:write("unexpected backend: ", tostring(meta.backend), "\n")
  elseif os.getenv("DOCLENS_TOC_REQUIRE_UNO") == "1" and meta.export_mode ~= "libreoffice_uno" then
    io.stderr:write("Linux UNO export required; plain conversion is not a pass\n")
  elseif check_stale and (meta.cache_hit or meta.schema_version ~= 3) then io.stderr:write("old PDF cache was reused\n")
  else exported, exit_code = meta, 0 end
  completed = true
end)
local function pump_until(done, seconds, update)
  local deadline = system.get_time() + seconds
  while not done() and system.get_time() < deadline do
    for key, thread in pairs(core.threads) do
      if thread.wake <= system.get_time() then
        local ok, wait = coroutine.resume(thread.cr)
        assert(ok, wait)
        if coroutine.status(thread.cr) == "dead" then
          core.threads[key] = nil
        else
          thread.wake = system.get_time() + math.max(0, wait or 0)
        end
      end
    end
    if update then update() end
    system.sleep(0.01)
  end
  return done()
end
if not pump_until(function() return completed end, 155) then io.stderr:write("prepare_pdf timed out\n") end
if exported and os.getenv("DOCLENS_TOC_CHECK_SCROLL") == "1" then
  local View = require "plugins.doclens.view"
  local v = View(path, {mode = "reading"})
  v.size.x, v.size.y = 1050, 700
  assert(pump_until(function() return v.md_view and v.md_view:is_ready() end, 15, function() v:update() end),
    "Reading Mode could not lay out the real TOC fixture")
  if PLATFORM == "Linux" then
    v:set_mode("exact")
    assert(pump_until(function()
      assert(not v.error_message, v.error_message)
      return v.exact_ready and #v.exact_pages == exported.page_count
    end, 25, function() v:update() end), "real Exact page geometry was not loaded")
    assert(v.exact_cache_hit and #v.exact_anchors == #exported.anchors)
    v.mode = "reading"
  else
    v.exact_ready, v.exact_anchors = true, exported.anchors
    for i in ipairs(exported.page_sizes) do
      local page = {index=i, y_offset=(i-1)*1100, target_h=1050, target_w=740}
      v.exact_pages[i], v.exact_pages_map[i] = page, page
    end
    v.exact_content_h = #v.exact_pages * 1100
  end
  local pairs = v:build_scroll_anchor_pairs()
  assert(#pairs > 2, "recovered headings did not map to real Reading Mode paragraphs")
  local point = pairs[2]
  v.md_view.scroll.to.y = point.reading_y
  local reading = v:capture_scroll_sync()
  v.mode = "exact"; v:apply_scroll_sync(reading)
  assert(math.abs(v.scroll.to.y - point.exact_y) < 1, "Reading -> Exact TOC anchor")
  local exact = {from="exact", exact_y=point.exact_y, ratio=0}
  v.mode = "reading"; v:apply_scroll_sync(exact)
  assert(math.abs(v.md_view.scroll.to.y - point.reading_y) < 1, "Exact -> Reading TOC anchor")
  v:dispose()
  print(("PASS %s cross-mode round trip using %d real title anchors"):format(engine, #pairs - 2))
end
if exported then
  if repaired_preview then exported.tested_repaired_preview = true end
  local f = assert(io.open(assert(os.getenv("DOCLENS_TOC_RESULT")), "wb"))
  assert(f:write(json.encode(exported))); f:close()
end
backend.shutdown_worker()
os.exit(exit_code)
