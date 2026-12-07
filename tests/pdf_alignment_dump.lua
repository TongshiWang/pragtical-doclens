-- Capture real DocLens metadata, PNGs and overlay draw calls under CLI/MockGPU.
io.stdout:setvbuf("no")
assert(USERDIR == os.getenv("DOCLENS_TEST_USERDIR") and USERDIR:gsub("\\", "/"):find("/doclens%-alignment%-"),
  "refusing to run outside disposable oracle USERDIR")
local core = require "core"
local json = require "core.json"
local backend = require "plugins.doclens.exact_backend"
local View = require "plugins.doclens.view"
local Text = require "plugins.doclens.exact_text_view"
local job_path = USERDIR .. PATHSEP .. "alignment.json"
local f = assert(io.open(job_path, "rb"))
local job = json.decode(f:read("*a")); f:close()
local original_draw = renderer.draw_rect

local function pump(done, seconds, label)
  local deadline = system.get_time() + seconds
  while not done() and system.get_time() < deadline do
    for key, thread in pairs(core.threads) do
      if thread.wake <= system.get_time() then
        local ok, delay = coroutine.resume(thread.cr)
        assert(ok, debug.traceback(thread.cr, tostring(delay)))
        if coroutine.status(thread.cr) == "dead" then core.threads[key] = nil
        else thread.wake = system.get_time() + math.max(0, delay or 0) end
      end
    end
    system.sleep(.002)
  end
  assert(done(), label .. " timed out")
end

local function await(label, start)
  local done, result, err
  local handle = start(function(v, e) done, result, err = true, v, e end)
  local ok, why = pcall(pump, function() return done end, 145, label)
  if not ok and handle and handle.cancel then handle:cancel() end
  assert(ok, why)
  return assert(result, err or label .. " failed")
end

local function draw(layer, index, x, y, w, h, alpha)
  local records = {}
  renderer.draw_rect = function(rx, ry, rw, rh, color)
    if color[4] == alpha or (alpha == 135 and color[4] == 87) then
      records[#records+1] = {(rx-x)/w, (ry-y)/h, (rx+rw-x)/w, (ry+rh-y)/h}
    end
  end
  layer:draw_page(index, x, y, w, h)
  renderer.draw_rect = original_draw
  return records
end

local function probe(layer, index, query, x, y, w, h)
  local f = layer.find
  f.open, f.needle, f.results, f.by_page, f.scanned, f.remaining = true, query.text:lower(), {}, {}, {}, 1
  layer:index_page(index)
  local matches = f.by_page[index]
  local match = matches[1]
  f.current = match
  local search = draw(layer, index, x, y, w, h, 135)
  f.open = false
  local selection, drag, selected = {}, {}, ""
  if match then
    layer.first, layer.last = {page=index, byte=match.a}, {page=index, byte=match.b}
    selection = draw(layer, index, x, y, w, h, 105)
  end
  local a, b = query.points[1], query.points[2]
  -- Mouse path uses exactly the same view rect as rendering, in scroll space.
  if layer:press(x+a[1]*w, y+a[2]*h) then
    layer:drag(x+b[1]*w, y+b[2]*h)
    layer:release()
    drag = draw(layer, index, x, y, w, h, 105)
    local first, last = layer:selection()
    if first and first.page == index and last.page == index then
      selected = layer:layer(index).text:sub(first.byte,last.byte-1)
    end
  end
  layer.first, layer.last = nil, nil
  return {count=#matches, search=search, selection=selection, drag=drag, selected=selected,
    navigation=match and {match.x, match.y} or nil}
end

local function configure_view(path, meta)
  local v = View(path, {defer_load=true, mode="exact"})
  v.deferred_load, v.exact_ready, v.exact_pdf_path = false, true, meta.pdf_path
  v.size.x, v.size.y = 4600, 6200
  for i, ps in ipairs(meta.page_sizes) do
    v.exact_pages[i] = {index=i, orig_w=ps.w, orig_h=ps.h}
  end
  v.exact_pages_map = v.exact_pages
  function v:schedule_viewport_render() end
  return v
end

local function raster(pdf, path, index, width, out)
  for pass = 1, 2 do
    local result = await("render page " .. index, function(cb)
      return backend.render_pages(pdf, path, {pages={index}, scale=1.5, target_width=width,
        force=true, quiet=true}, cb)
    end)
    local page = assert(result.pages[1], "missing rendered page")
    assert(#result.pages == 1 and page.page == index and not page.cache_hit, "render did not redraw requested page")
    local png = assert(io.open(page.path, "rb")); local bytes = png:read("*a"); png:close()
    local copy = assert(io.open(out .. "-" .. pass .. ".png", "wb"))
    assert(copy:write(bytes)); assert(copy:close())
  end
end

local function capture()
  local path = job.path
  local meta = await("prepare PDF", function(cb)
    return backend.prepare_pdf(path, {backend=job.office, force=true}, cb)
  end)
  assert(not job.office or meta.backend == job.office, "unexpected Office engine: " .. tostring(meta.backend))
  assert(job.office ~= "libreoffice" or meta.export_mode == "libreoffice_uno", "UNO export required (no silent fallback)")
  local v = configure_view(path, meta)
  local layers = {}
  for _, mode in ipairs(job.extractors) do
    layers[mode] = Text.new(v, function(s) return s end, meta.pdf_path,
      {backend=mode, pdfium_path=job.pdfium, pdftotext_path=job.pdftotext})
  end
  local records = {}
  for _, spec in ipairs(job.pages) do
    local index, rec = spec.page, {page=spec.page, extract={}, frames={}}
    local p = assert(v.exact_pages[index], "missing metadata page")
    for _, mode in ipairs(job.extractors) do
      local layer = layers[mode]
      local units
      core.add_thread(function()
        layer:open_source()
        assert(layer.backend == mode, "requested extractor unavailable: " .. mode)
        local raw, err = layer.source:page(index)
        units = assert(raw, err).units
        layer:store_page(index, raw)
      end)
      pump(function() return units ~= nil end, 30, mode .. " page " .. index)
      rec.extract[mode] = units
    end
    for _, zoom in ipairs({1, 2, 3}) do
      v.zoom_mode, v.zoom_scale = "custom", zoom
      v:layout_exact_pages()
      v.scroll.y = p.y_offset
      local x, y, w, h = v:exact_page_rect(p)
      local prefix = job.output .. "-p" .. index .. "-z" .. zoom
      local target = zoom > 1 and w or nil
      raster(meta.pdf_path, path, index, target, prefix)
      local frame = {zoom=zoom, display={w,h}, prefix=prefix,
        requested_width=target and math.min(3200, math.max(400, math.ceil(target/100)*100)), probes={}}
      for _, mode in ipairs(job.extractors) do
        local probes = {}
        for _, q in ipairs(spec.queries) do probes[q.text] = probe(layers[mode], index, q, x, y, w, h) end
        frame.probes[mode] = probes
      end
      rec.frames[#rec.frames+1] = frame
    end
    records[#records+1] = rec
  end
  for _, layer in pairs(layers) do layer:close() end
  v:dispose()
  return {metadata=meta, records=records}
end

local ok, result = xpcall(capture, debug.traceback)
renderer.draw_rect = original_draw
backend.shutdown_worker()
if not ok then io.stderr:write(result, "\n"); os.exit(1) end
local out = assert(io.open(job.output .. ".json", "wb"))
assert(out:write(json.encode(result))); assert(out:close())
print("PASS alignment capture")
