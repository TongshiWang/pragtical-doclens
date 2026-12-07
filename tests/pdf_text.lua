-- Use pragtical.com run tests/pdf_text.lua from a disposable portable install.
-- DOCLENS_TEST_USERDIR must equal USERDIR. DOCLENS_TEST_TEXT_BACKEND is one of
-- pdfium, pdftotext (Poppler), xpdf (incompatible CLI), none, auto. For forced
-- PDFium set DOCLENS_TEST_PDFIUM to a DLL path. Set DOCLENS_TEST_PDFTOTEXT to
-- the CLI path. Auto expects PDFium to be discoverable without an override.
-- Optional: DOCLENS_TEST_REAL_PDF points to a private copy of the CJK sample.
io.stdout:setvbuf("no")
assert(os.getenv("DOCLENS_TEST_USERDIR") == USERDIR, "disposable DOCLENS_TEST_USERDIR required")
assert(USERDIR:gsub("\\", "/"):find("/doclens%-"), "use a doclens-* temporary directory")
local ffi = require "ffi"
assert(ffi.abi("64bit"), "PDF extractor test requires 64-bit LuaJIT")
local mode = assert(os.getenv("DOCLENS_TEST_TEXT_BACKEND"))
local ok, pdf_text = pcall(require, "plugins.doclens.pdf_text")
assert(ok, "PDF text extractor missing: " .. tostring(pdf_text))
local common = require "core.common"
local root = USERDIR .. PATHSEP .. "pdf-text-fixtures"
assert(common.mkdirp(root))
local fixture = root .. PATHSEP .. "旋转 & rotation.pdf"
local function write_fixture(path)
  local objects = {
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Count 4 /Kids [5 0 R 6 0 R 7 0 R 8 0 R] >>",
    "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
  }
  local stream = "BT /F1 12 Tf 50 170 Td (Alpha & Beta) Tj 0 -25 Td (Second line) Tj ET\n"
  objects[4] = ('<< /Length %d >>\nstream\n%sendstream'):format(#stream, stream)
  for i = 0, 3 do
    objects[5 + i] = ([=[<< /Type /Page /Parent 2 0 R /MediaBox [0 0 340 200]
      /CropBox [20 10 320 190] /Rotate %d /Resources << /Font << /F1 3 0 R >> >> /Contents 4 0 R >>]=]):format(i * 90)
  end
  local data, offsets = "%PDF-1.4\n", {}
  for i, obj in ipairs(objects) do
    offsets[i] = #data
    data = data .. ("%d 0 obj\n%s\nendobj\n"):format(i, obj)
  end
  local start = #data
  data = data .. ("xref\n0 %d\n0000000000 65535 f \n"):format(#objects + 1)
  for _, offset in ipairs(offsets) do
    data = data .. ("%010d 00000 n \n"):format(offset)
  end
  local file = assert(io.open(path, "wb"))
  assert(file:write(data, ("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"):format(#objects + 1, start)))
  assert(file:close())
end

local function run_in_coroutine(fn)
  local thread = coroutine.create(fn)
  while true do
    local resumed, a, b = coroutine.resume(thread)
    assert(resumed, debug.traceback(thread, tostring(a)))
    if coroutine.status(thread) == "dead" then return a, b end
    assert(type(a) == "number", "extractor yielded an invalid delay")
    if a > 0 then system.sleep(a) end
  end
end

local function check_units(page)
  local all, alpha, newline = {}, nil, false
  for _, unit in ipairs(page.units) do
    assert(type(unit.text) == "string" and #unit.text > 0)
    all[#all + 1] = unit.text
    if unit.text:match("^%s+$") then
      assert(unit.x0 == nil and unit.y0 == nil and unit.x1 == nil and unit.y1 == nil)
      if unit.text:find("\n", 1, true) then newline = true end
    elseif unit.x0 then
      -- With Rotate=90 the second logical line can be first in the backend's
      -- reading order. Compare the same visual glyph/word on all four pages.
      if unit.text == "A" or unit.text == "Alpha" then alpha = unit end
      assert(unit.x0 >= 0 and unit.y0 >= 0 and unit.x1 <= 1 and unit.y1 <= 1)
      assert(unit.x0 < unit.x1 and unit.y0 < unit.y1, "degenerate unit geometry")
    end
  end
  return table.concat(all), alpha, newline
end

local cases = {
  { .10, .10 }, -- projected PDF point ~ (30,20) in a 300x180 crop
  { .89, .10 },
  { .90, .89 },
  { .11, .90 },
}
local pdfium_path = os.getenv("DOCLENS_TEST_PDFIUM")
local cli_path = os.getenv("DOCLENS_TEST_PDFTOTEXT")
local function open(path, signature, backend, cache_dir)
  return assert(pdf_text.open(path, {
    cache_dir = cache_dir, signature = signature,
    backend = backend or mode, pdfium_path = pdfium_path, pdftotext_path = cli_path,
  }))
end
local function get(ctx, index)
  return run_in_coroutine(function() return ctx:page(index) end)
end

local function run_real_view(real)
  local core = require "core"
  local View = require "plugins.doclens.view"
  local Text = require "plugins.doclens.exact_text_view"
  require "plugins.doclens"
  local v = View(real, {defer_load = true, mode = "exact"})
  v.deferred_load, v.exact_ready, v.exact_pdf_path = false, true, real
  v.size.x, v.size.y = 1150, 820
  for i = 1, 8 do v.exact_pages[i] = {index=i, orig_w=595, orig_h=842} end
  v.exact_pages_map = v.exact_pages
  function v:schedule_viewport_render() end
  core.root_view:get_active_node_default():add_view(v)
  v:layout_exact_pages()
  local t = Text.new(v, function(s) return s end, real,
    {backend=mode, pdfium_path=pdfium_path, pdftotext_path=cli_path})
  v.exact_text = t
  core.on_event("keypressed", "left ctrl", false)
  core.on_event("keypressed", "f", false)
  core.on_event("keyreleased", "left ctrl")
  assert(t.find.open, "Ctrl+F must open exact search")
  core.on_event("textinput", "系统")
  local deadline = system.get_time() + 25
  while t.find.remaining > 0 and system.get_time() < deadline do
    for key, thread in pairs(core.threads) do
      if thread.wake <= system.get_time() then
        local ok, wait = coroutine.resume(thread.cr)
        assert(ok, wait)
        if coroutine.status(thread.cr) == "dead" then core.threads[key] = nil
        else thread.wake = system.get_time() + math.max(0, wait or 0) end
      end
    end
    system.sleep(0.005)
  end
  local f = t.find
  assert(f.remaining == 0 and #f.results > 1 and f.current, "real Chinese search did not finish")
  local first = f.current.page
  for _ = 1, #f.results do
    t:step(1)
    if f.current.page ~= first then break end
  end
  assert(f.current.page ~= first, "find next did not reach another page")
  local target = f.current
  local page, layer = v.exact_pages[target.page], assert(t:layer(target.page))
  local highlight
  for _, scale in ipairs({2, 3}) do
    v.zoom_mode, v.zoom_scale = "fixed", scale
    v:layout_exact_pages(); t:go(target)
    local px, py, pw, ph = v:exact_page_rect(page)
    local draw, boxes = renderer.draw_rect, {}
    renderer.draw_rect = function(x, y, w, h, color)
      if color[1] == 245 then boxes[#boxes+1] = { (x-px)/pw, (y-py)/ph, w/pw, h/ph } end
    end
    local ok, err = pcall(t.draw_page, t, page.index, px, py, pw, ph)
    renderer.draw_rect = draw
    assert(ok, err)
    assert(#boxes > 0, "current result must draw highlighted glyphs")
    if highlight then
      assert(#boxes == #highlight)
      for i, box in ipairs(boxes) do
        for j, n in ipairs(box) do assert(math.abs(n - highlight[i][j]) < 0.002) end
      end
    else highlight = boxes end
  end
  assert(layer.text:sub(target.a, target.a+2) == "系")
  local px, py, pw, ph = v:exact_page_rect(page)
  -- Exercise drag/copy against the painted single-character selection rather
  -- than reimplementing the legacy equal-character-width approximation here.
  -- The alignment oracle separately checks painting against independent ink.
  local draw, glyph = renderer.draw_rect, nil
  t.first, t.last = {page=page.index, byte=target.a}, {page=page.index, byte=target.a+3}
  renderer.draw_rect = function(x, y, w, h, color)
    if color[1] == 54 then assert(not glyph); glyph = {x, y, w, h} end
  end
  local ok, err = pcall(t.draw_page, t, page.index, px, py, pw, ph)
  renderer.draw_rect = draw
  t.first, t.last = nil, nil
  assert(ok, err)
  assert(glyph, "single glyph selection did not draw")
  local y, x1, x2 = glyph[2]+.5*glyph[4], glyph[1]+.10*glyph[3], glyph[1]+.90*glyph[3]
  assert(v:on_mouse_pressed("left", x1, y, 1))
  v:on_mouse_moved(x2, y, x2-x1, 0)
  v:on_mouse_released("left", x2, y)
  assert(v:has_selection(), "real glyph drag did not select")
  local clipboard, copy = nil, system.set_clipboard
  system.set_clipboard = function(text) clipboard = text end
  local ok, copied = pcall(v.copy_selection, v)
  system.set_clipboard = copy
  assert(ok and copied == "系" and clipboard == "系", "wrong real PDF clipboard text")
  local matches = #f.results
  v:dispose()
  print(("%s real CJK drag/copy, Ctrl+F, %d matches across pages, 200%%/300%% highlight geometry"):format(mode, matches))
end

local function run()
  if mode == "none" then
    local ctx = open(fixture, "v1")
    assert(ctx.backend == nil and get(ctx, 1) == nil, "no extractor must degrade gracefully")
    ctx:close()
    ctx:close()
    assert(get(ctx, 1) == nil, "a closed context must not extract")
    ctx = pdf_text.open(fixture, { pdfium_path = fixture, pdftotext_path = fixture })
    assert(ctx.backend == nil and get(ctx, 1) == nil, "auto must tolerate missing binaries")
    ctx:close()
    return
  end
  write_fixture(fixture)
  if mode == "xpdf" then
    local ctx = open(fixture, nil, "pdftotext")
    local thread = coroutine.create(function() return ctx:page(1) end)
    assert(coroutine.resume(thread))
    assert(coroutine.status(thread) == "suspended", "capability check must not block")
    local ok, result, reason
    repeat system.sleep(0.01); ok, result, reason = coroutine.resume(thread); assert(ok, result)
    until coroutine.status(thread) == "dead"
    assert(not result and reason == "pdftotext does not support positioned text" and not ctx.backend, reason)
    assert(not get(ctx, 2), "do not retry incompatible Xpdf on every page")
    ctx:close()
    return
  end
  local ctx = open(fixture, "v1", nil, root)
  local expected_backend = mode == "auto" and "pdfium" or mode
  assert(ctx.backend == expected_backend, "wanted " .. expected_backend .. ", got " .. tostring(ctx.backend))
  assert(get(ctx, 0) == nil and get(ctx, 1.5) == nil and get(ctx, 5) == nil, "page bounds")
  for i, expectation in ipairs(cases) do
    local page = assert(get(ctx, i))
    local content, alpha, newline = check_units(page)
    assert(content:find("Alpha & Beta", 1, true) and content:find("Second line", 1, true), content)
    assert(newline and alpha, "expected both newline and positioned units")
    assert(alpha.dir == i-1, "positioned units must carry the displayed reading direction")
    local x, y = (alpha.x0 + alpha.x1) / 2, (alpha.y0 + alpha.y1) / 2
    print(("%s rotate=%d Alpha box center: %.3f %.3f"):format(mode, (i - 1) * 90, x, y))
    assert(math.abs(x - expectation[1]) < .075 and math.abs(y - expectation[2]) < .075,
      ("rotation %d: normalized glyph position %.3f, %.3f expected near %.2f, %.2f"):format((i - 1) * 90, x, y, expectation[1], expectation[2]))
  end
  ctx:close()
  assert(get(ctx, 1) == nil, "a closed context must not read cached text")
  assert(os.remove(fixture), "extractor must release input file before close returns")
  ctx = open(fixture, "v1", nil, root)
  assert(get(ctx, 1), "same signature should lazily read the persisted page")
  local _, cached_alpha = check_units(assert(get(ctx, 4)))
  assert(cached_alpha and cached_alpha.dir == 3, "reading direction must survive disk cache")
  assert(get(ctx, 5) == nil, "uncached page should not be synthesized")
  ctx:close()
  ctx = open(fixture, "v2", nil, root)
  assert(get(ctx, 1) == nil, "different signature must not reuse the previous page")
  ctx:close()
  if mode == "pdftotext" then
    write_fixture(fixture)
    ctx = pdf_text.open(fixture, { pdfium_path = fixture .. ".missing", pdftotext_path = cli_path })
    assert(ctx.backend == "pdftotext" and get(ctx, 2), "auto without PDFium must fall back to Poppler")
    ctx:close()
    ctx = open(fixture)
    local worker = coroutine.create(function() return ctx:page(1) end)
    assert(coroutine.resume(worker))
    assert(coroutine.status(worker) == "suspended", "pdftotext must yield while the process is active")
    ctx:close()
    local resumed, result = coroutine.resume(worker)
    assert(resumed and result == nil and coroutine.status(worker) == "dead", "close must cancel extraction")
  end
  local real = os.getenv("DOCLENS_TEST_REAL_PDF")
  if real then
    ctx = open(real)
    local found, phrase = 0, false
    for i = 1, 8 do
      local page = assert(get(ctx, i))
      local content = check_units(page)
      phrase = phrase or content:find("汽车租赁公司业务管理", 1, true) ~= nil
      for _, unit in ipairs(page.units) do
        if unit.x0 and unit.text:find("[\228-\233][\128-\191][\128-\191]") then found = found + 1 end
      end
    end
    ctx:close()
    assert(found >= 20, "expected positioned Chinese text in copied real PDF")
    assert(phrase, "expected the original consecutive Chinese title in reading order")
    print(("%s positioned CJK units (pages 1-8): %d"):format(mode, found))
    run_real_view(real)
  end
end

local passed, err = xpcall(run, debug.traceback)
for _, name in ipairs(system.list_dir(root) or {}) do
  os.remove(root .. PATHSEP .. name)
end
system.rmdir(root)
if not passed then io.stderr:write(tostring(err), "\n"); os.exit(1) end
print(mode .. " pdf_text PASS")
