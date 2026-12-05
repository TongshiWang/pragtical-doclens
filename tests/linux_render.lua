-- Run with tests/linux_wsl.sh in a disposable portable Pragtical.
assert(PLATFORM == "Linux" and USERDIR == os.getenv("DOCLENS_TEST_USERDIR"))
local core = require "core"
local backend = require "plugins.doclens.exact_backend"
local pdf = USERDIR .. "/旋转 & CropBox.pdf"
local stream = "BT /F1 12 Tf 50 170 Td (Alpha Beta) Tj ET\n"
local objects = {
  "<< /Type /Catalog /Pages 2 0 R >>",
  "<< /Type /Pages /Count 4 /Kids [5 0 R 6 0 R 7 0 R 8 0 R] >>",
  "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
  ("<< /Length %d >>\nstream\n%sendstream"):format(#stream, stream),
}
for i = 0, 3 do
  objects[5+i] = ([[<< /Type /Page /Parent 2 0 R /MediaBox [0 0 340 200]
    /CropBox [20 10 320 190] /Rotate %d /Resources << /Font << /F1 3 0 R >> >> /Contents 4 0 R >>]]):format(i*90)
end
local data, offsets = "%PDF-1.4\n", {}
for i, obj in ipairs(objects) do
  offsets[i] = #data
  data = data .. ("%d 0 obj\n%s\nendobj\n"):format(i, obj)
end
local xref = #data
local f = assert(io.open(pdf, "wb"))
f:write(data, "xref\n0 9\n0000000000 65535 f \n")
for _, offset in ipairs(offsets) do f:write(("%010d 00000 n \n"):format(offset)) end
assert(f:write(("trailer\n<< /Size 9 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n"):format(xref)))
assert(f:close())

local function result(start)
  local done, value, err
  start(function(v, e) done, value, err = true, v, e end)
  local deadline = system.get_time() + 25
  while not done and system.get_time() < deadline do
    for key, thread in pairs(core.threads) do
      if thread.wake <= system.get_time() then
        local ok, delay = coroutine.resume(thread.cr)
        assert(ok, delay)
        if coroutine.status(thread.cr) == "dead" then core.threads[key] = nil
        else thread.wake = system.get_time() + (delay or 0) end
      end
    end
    system.sleep(.005)
  end
  return assert(value, err or "backend timed out")
end
local function png_size(path)
  local png = assert(io.open(path, "rb")); local bytes = png:read(24); png:close()
  assert(bytes:sub(1, 8) == "\137PNG\r\n\26\n")
  local function uint(i)
    local a, b, c, d = bytes:byte(i, i+3)
    return ((a*256+b)*256+c)*256+d
  end
  return uint(17), uint(21)
end
local function run()
  local meta = result(function(cb) backend.prepare_pdf(pdf, {}, cb) end)
  assert(meta.page_count == 4)
  for i, p in ipairs(meta.page_sizes) do
    local w, h = 300, 180
    if i % 2 == 0 then w, h = h, w end
    assert(p.page == i and p.w == w and p.h == h, ("page %d size %gx%g; expected %dx%d"):format(i,p.w,p.h,w,h))
  end
  local initially = result(function(cb) backend.render_pages(pdf, pdf, {pages={2}, scale=1.5}, cb) end)
  assert(#initially.pages == 1 and initially.pages[1].page == 2, "not an on-demand render")
  local w, h = png_size(initially.pages[1].path)
  assert(w == 360 and h == 600, ("expected rotated CropBox at 144 DPI, got %dx%d"):format(w,h))
  local base = result(function(cb) backend.render_pages(pdf, pdf, {pages={1,3,4}, scale=1.5}, cb) end)
  local hd = result(function(cb) backend.rerender_pages(pdf, pdf, {1,2,3,4}, 1900, cb) end)
  assert(#base.pages == 3 and #hd.pages == 4)
  for _, item in ipairs(base.pages) do
    local p = meta.page_sizes[item.page]
    local bw, bh = png_size(item.path)
    assert(bw == 2*p.w and bh == 2*p.h, ("page %d base PNG %dx%d"):format(item.page,bw,bh))
  end
  for _, item in ipairs(hd.pages) do
    local p = meta.page_sizes[item.page]
    local zw, zh = png_size(item.path)
    assert(zw == 1900 and math.abs(zh - zw*p.h/p.w) <= 1, ("page %d HD PNG %dx%d"):format(item.page,zw,zh))
  end
  print("PASS linux_render: four rotations, CropBox, on-demand pages, 1900px HD")
end
local ok, err = xpcall(run, debug.traceback)
backend.shutdown_worker()
if not ok then io.stderr:write(err, "\n"); os.exit(1) end
