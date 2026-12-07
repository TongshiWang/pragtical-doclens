-- Lazy extraction of text from an already-rendered exact-layout PDF.
-- Units are in reading order; boxes are in displayed, normalized top-left coordinates.
local common = require "core.common"
local unix = require "plugins.doclens.unix_tools"
local pdf_text, Context = {}, {}
Context.__index = Context

local WINDOWS = PLATFORM == "Windows"
local MAX_PAGE_BYTES = 16 * 1024 * 1024
local CACHE_VERSION = "DOCLENS-PDF-TEXT-3\n"
local TIMEOUT = 20

local function pause(seconds)
  if coroutine.running() and (not coroutine.isyieldable or coroutine.isyieldable()) then
    coroutine.yield(seconds)
  elseif seconds > 0 then
    system.sleep(seconds)
  end
end

local function is_file(path)
  local info = path and system.get_file_info(path)
  return info and info.type == "file"
end

local function path_dirs()
  return (os.getenv("PATH") or ""):gmatch(WINDOWS and "[^;]+" or "[^:]+")
end

local function absolute(path)
  if WINDOWS then return path:match("^%a:[/\\]") or path:match("^[/\\][/\\]") end
  return path:sub(1, 1) == "/"
end

local function find_programs(name, explicit)
  if explicit then return is_file(explicit) and {explicit} or {} end
  name = "/" .. name .. (WINDOWS and ".exe" or "")
  local paths, seen = {}, {}
  local probes = 0
  for dir in path_dirs() do
    probes = probes + 1
    if probes % 8 == 0 then pause(0) end
    dir = dir:gsub('^"(.*)"$', "%1")
    local path = dir .. name
    local key = WINDOWS and path:lower() or path
    if not seen[key] and absolute(dir) and is_file(path) then
      paths[#paths + 1], seen[key] = path, true
    end
  end
  return paths
end

local function utf8(cp)
  if cp <= 0 or cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff) then return nil end
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then return string.char(0xc0 + math.floor(cp / 64), 0x80 + cp % 64) end
  if cp < 0x10000 then
    return string.char(0xe0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return string.char(0xf0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
    0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

local function is_space(cp)
  return (cp >= 9 and cp <= 13) or cp == 32 or cp == 0x85 or cp == 0xa0 or cp == 0x1680
    or (cp >= 0x2000 and cp <= 0x200a) or cp == 0x2028 or cp == 0x2029 or cp == 0x202f
    or cp == 0x205f or cp == 0x3000
end

local function box(text, x0, y0, x1, y1)
  local unit = { text = text }
  if not (x0 and y0 and x1 and y1 and x0 < x1 and y0 < y1) then return unit end
  -- Glyphs in the margins can extend past a crop edge.
  x0, y0, x1, y1 = math.max(0, x0), math.max(0, y0), math.min(1, x1), math.min(1, y1)
  if x0 < x1 and y0 < y1 then
    unit.x0, unit.y0, unit.x1, unit.y1 = x0, y0, x1, y1
  end
  return unit
end

-- Prefer the stable PDFium API shared by stock and LibreOffice builds. LoadMemory
-- avoids PDFium's platform filename encoding and retains the input until CloseDocument.
local api_specs = {
  { "void", "FPDF_InitLibrary", "void" },
  { "void *", "FPDF_LoadMemDocument", "const void *, int, const char *" },
  { "void", "FPDF_CloseDocument", "void *" },
  { "int", "FPDF_GetPageCount", "void *" },
  { "void *", "FPDF_LoadPage", "void *, int" },
  { "void", "FPDF_ClosePage", "void *" },
  { "int", "FPDF_PageToDevice", "void *, int, int, int, int, int, double, double, int *, int *" },
  { "void *", "FPDFText_LoadPage", "void *" },
  { "void", "FPDFText_ClosePage", "void *" },
  { "int", "FPDFText_CountChars", "void *" },
  { "unsigned int", "FPDFText_GetUnicode", "void *, int" },
  { "int", "FPDFText_GetCharBox", "void *, int, double *, double *, double *, double *" },
  { "int", "FPDFText_GetLooseCharBox", "void *, int, doclens_pdf_rectf *", true },
}
local ffi_ready, ffi
local loaded_libs = {}

local function ensure_ffi()
  if ffi_ready then return ffi ~= nil end
  ffi_ready = true
  local ok, lib = pcall(require, "ffi")
  if not ok then return false end
  local decls = {"typedef struct { float left, top, right, bottom; } doclens_pdf_rectf;"}
  for _, spec in ipairs(api_specs) do
    decls[#decls + 1] = ("%s %s(%s);"):format(spec[1], spec[2], spec[3])
  end
  if WINDOWS then
    decls[#decls + 1] = [[
      int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char *, int, wchar_t *, int);
      void * __stdcall LoadLibraryExW(const wchar_t *, void *, unsigned long);
      void * __stdcall GetProcAddress(void *, const char *);
      int __stdcall FreeLibrary(void *);
      unsigned long __stdcall GetLogicalDrives(void);
      unsigned int __stdcall GetDriveTypeW(const wchar_t *);
    ]]
  end
  if not pcall(lib.cdef, table.concat(decls, "\n")) then return false end
  ffi = lib
  return true
end

local function load_library(path)
  local api = loaded_libs[path]
  if api then return api end
  api = {}
  if WINDOWS then
    local win_path = path:gsub("/", "\\")
    local wide = ffi.new("wchar_t[?]", #win_path + 1)
    if ffi.C.MultiByteToWideChar(65001, 0, win_path, -1, wide, #win_path + 1) == 0 then return nil end
    -- Include the DLL's own directory for LibreOffice's ICU/lcms dependencies,
    -- without changing the process-wide DLL search path or searching the CWD.
    local handle = ffi.C.LoadLibraryExW(wide, nil, 0x1100)
    if handle == nil then return nil end
    for _, spec in ipairs(api_specs) do
      local ptr = ffi.C.GetProcAddress(handle, spec[2])
      if ptr ~= nil then
        api[spec[2]] = ffi.cast(("%s (__stdcall *)(%s)"):format(spec[1], spec[3]), ptr)
      elseif not spec[4] then
        ffi.C.FreeLibrary(handle); return nil
      end
    end
    api.library = handle
  else
    local ok, library = pcall(ffi.load, path)
    if not ok then return nil end
    for _, spec in ipairs(api_specs) do
      local present, func = pcall(function() return library[spec[2]] end)
      if present then api[spec[2]] = func
      elseif not spec[4] then return nil end
    end
    api.library = library
  end
  -- PDFium initialization belongs to the process; contexts own documents/pages,
  -- not the library instance. Do not tear down a DLL used by other contexts.
  api.FPDF_InitLibrary()
  loaded_libs[path] = api
  return api
end

local capture_cli

local function linux_pdfium()
  local names = { "libpdfium.so", "libpdfiumlo.so" }
  local visited = {}
  local function from(dir)
    if not dir or visited[dir] then return end
    visited[dir] = true
    for _, name in ipairs(names) do
      local path = dir .. "/" .. name
      local api = is_file(path) and load_library(path)
      if api then return api end
    end
  end
  local triplet = ({x64="x86_64-linux-gnu", arm64="aarch64-linux-gnu", x86="i386-linux-gnu"})[ffi.arch]
  if triplet then
    local api = from("/usr/lib/" .. triplet)
    if api then return api end
  end
  for _, dir in ipairs({"/usr/lib", "/usr/lib64", "/usr/local/lib", "/usr/lib/libreoffice/program",
      "/usr/lib64/libreoffice/program", "/usr/local/lib/libreoffice/program"}) do
    local api = from(dir)
    if api then return api end
  end
  local soffice = unix.soffice()
  if soffice then
    local dir = unix.program_dir(soffice, function(path)
      local status, resolved = capture_cli({}, {"readlink", "-f", "--", path}, 2)
      if status == 0 then return resolved:gsub("[\r\n]+$", "") end
    end)
    return from(dir)
  end
end

local function discover_pdfium(explicit)
  if not ensure_ffi() then return nil end
  if explicit then
    return absolute(explicit) and is_file(explicit) and load_library(explicit) or nil
  end
  if PLATFORM == "Linux" then return linux_pdfium() end
  if not WINDOWS then return load_library("pdfium") end

  local function in_dir(dir, name)
    if not dir or not absolute(dir) then return nil end
    local path = dir .. PATHSEP .. name
    return is_file(path) and load_library(path) or nil
  end
  for _, dir in ipairs({ EXEDIR, DATADIR, USERDIR .. "/plugins/doclens" }) do
    local api = in_dir(dir, "pdfium.dll")
    if api then return api end
  end
  local program_files = os.getenv("ProgramFiles")
  local api = program_files and in_dir(program_files .. "/LibreOffice/program", "pdfiumlo.dll")
  if api then return api end
  local probes = 0
  for dir in path_dirs() do
    probes = probes + 1
    if probes % 8 == 0 then pause(0) end
    dir = dir:gsub('^"(.*)"$', "%1")
    api = in_dir(dir, "pdfium.dll") or in_dir(dir, "pdfiumlo.dll")
    if api then return api end
  end
  -- LibreOffice can be installed as <drive>:\LibreOffice (not on PATH).
  local mask = tonumber(ffi.C.GetLogicalDrives())
  for i = 0, 25 do
    if math.floor(mask / 2 ^ i) % 2 == 1 then
      local drive = ffi.new("wchar_t[4]", string.byte("A") + i, 58, 92, 0)
      if ffi.C.GetDriveTypeW(drive) == 3 then -- fixed drive; never probe network/removable drives
        api = in_dir(string.char(string.byte("A") + i) .. ":/LibreOffice/program", "pdfiumlo.dll")
        if api then return api end
      end
    end
  end
end

local discovered_api, discovered_path, discovery_time
local function find_pdfium(explicit)
  if explicit then return discover_pdfium(explicit) end
  local path = os.getenv("PATH") or ""
  if discovered_path == path and (discovered_api or system.get_time() - discovery_time < 10) then
    return discovered_api
  end
  local api = discover_pdfium()
  discovered_api, discovered_path, discovery_time = api, path, system.get_time()
  return api
end

local function open_document(ctx)
  if ctx.doc then return ctx.doc end
  local file = io.open(ctx.path, "rb")
  if not file then return nil end
  ctx.source_file = file
  local size = file:seek("end")
  if not size or size < 1 or size > 0x7fffffff or not file:seek("set", 0) then
    file:close(); ctx.source_file = nil
    return nil
  end
  local parts = {}
  local total = 0
  while total < size do
    local data = file:read(math.min(size - total, 4 * 1024 * 1024))
    if not data or #data == 0 then break end
    parts[#parts + 1] = data
    total = total + #data
    if total < size then
      pause(0)
      if ctx.closed then return nil end
    end
  end
  file:close(); ctx.source_file = nil
  if total ~= size then return nil end
  local bytes = #parts == 1 and parts[1] or table.concat(parts)
  pause(0)
  if ctx.closed then return nil end
  local doc = ctx.pdfium.FPDF_LoadMemDocument(bytes, #bytes, nil)
  if doc == nil then return nil end
  ctx.bytes, ctx.doc = bytes, doc
  return doc
end

local function close_page(ctx)
  if ctx.native_text then ctx.pdfium.FPDFText_ClosePage(ctx.native_text); ctx.native_text = nil end
  if ctx.native_page then ctx.pdfium.FPDF_ClosePage(ctx.native_page); ctx.native_page = nil end
end

local function extract_pdfium(ctx, index)
  local api = ctx.pdfium
  local doc = open_document(ctx)
  if not doc then return nil, "PDFium could not open the PDF" end
  pause(0)
  if ctx.closed then return nil, "closed" end
  if index > api.FPDF_GetPageCount(doc) then return nil, "page out of range" end
  local page = api.FPDF_LoadPage(doc, index - 1)
  if page == nil then return nil, "PDFium could not load the page" end
  ctx.native_page = page
  pause(0)
  if ctx.closed then return nil, "closed" end
  local text = api.FPDFText_LoadPage(page)
  if text == nil then return nil, "PDFium could not read the page text" end
  ctx.native_text = text
  pause(0)
  if ctx.closed then return nil, "closed" end
  local count = api.FPDFText_CountChars(text)
  if count < 0 then return nil, "PDFium could not count the page characters" end

  local l, r, b, t = ffi.new("double[1]"), ffi.new("double[1]"), ffi.new("double[1]"), ffi.new("double[1]")
  local a, c, x, y = ffi.new("int[1]"), ffi.new("int[1]"), ffi.new("int[1]"), ffi.new("int[1]")
  local units, last_cr = {}, false
  -- A large synthetic viewport preserves subpixel geometry. rotate=0 is extra
  -- rotation: PDFium still applies the page's own Rotate and crop transformation.
  local dim = 1000000
  local dir = 0
  if api.FPDF_PageToDevice(page, 0, 0, dim, dim, 0, 0, 0, a, c) ~= 0
    and api.FPDF_PageToDevice(page, 0, 0, dim, dim, 0, 72, 0, x, y) ~= 0 then
    local dx, dy = x[0] - a[0], y[0] - c[0]
    dir = math.abs(dy) > math.abs(dx) and (dy > 0 and 1 or 3) or (dx >= 0 and 0 or 2)
  end
  local loose = api.FPDFText_GetLooseCharBox and ffi.new("doclens_pdf_rectf[1]")
  for i = 0, count - 1 do
    local cp = tonumber(api.FPDFText_GetUnicode(text, i))
    local content = utf8(cp)
    if content and (cp >= 32 or is_space(cp)) and not (cp == 10 and last_cr) then
      local unit = { text = cp == 13 and "\n" or content }
      if not is_space(cp) and api.FPDFText_GetCharBox(text, i, l, r, b, t) ~= 0
        and api.FPDF_PageToDevice(page, 0, 0, dim, dim, 0, l[0], b[0], a, c) ~= 0
        and api.FPDF_PageToDevice(page, 0, 0, dim, dim, 0, r[0], t[0], x, y) ~= 0 then
        unit = box(content, math.min(a[0], x[0]) / dim, math.min(c[0], y[0]) / dim,
          math.max(a[0], x[0]) / dim, math.max(c[0], y[0]) / dim)
        if unit.x0 then
          unit.dir = dir
          -- Tight ink boxes are appropriate for painting, not caret placement:
          -- a click inside a punctuation character's side bearing still selects it.
          if loose and api.FPDFText_GetLooseCharBox(text, i, loose) ~= 0
            and api.FPDF_PageToDevice(page, 0, 0, dim, dim, 0, loose[0].left, loose[0].bottom, a, c) ~= 0
            and api.FPDF_PageToDevice(page, 0, 0, dim, dim, 0, loose[0].right, loose[0].top, x, y) ~= 0 then
            local lo, hi = a[0], x[0]
            if dir % 2 == 1 then lo, hi = c[0], y[0] end
            lo, hi = math.max(0, math.min(lo, hi) / dim), math.min(1, math.max(lo, hi) / dim)
            if lo < hi then unit.hit_lo, unit.hit_hi = lo, hi end
          end
        end
      end
      units[#units + 1] = unit
    end
    last_cr = cp == 13
    if i % 192 == 191 then
      pause(0)
      if ctx.closed then return nil, "closed" end
    end
  end
  return { units = units }
end

local function stop_process(ctx)
  if not ctx.proc then return end
  local proc = ctx.proc
  ctx.proc = nil
  pcall(proc.kill, proc)
  pcall(proc.wait, proc, 100)
end

capture_cli = function(ctx, argv, timeout)
  local ok, proc = pcall(process.start, argv, {
    stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_PIPE, stderr = process.REDIRECT_PIPE,
    env = { LC_ALL = "C" },
  })
  if not ok or not proc then return nil, "could not start " .. argv[1] end
  ctx.proc = proc
  local chunks, size, started = {}, 0, system.get_time()
  local diagnostic = ""
  local exited
  repeat
    local drained = false
    for _ = 1, 64 do
      local read_ok, chunk = pcall(proc.read_stdout, proc, 8192)
      if not read_ok or not chunk or #chunk == 0 then drained = true; break end
      size = size + #chunk
      if size > MAX_PAGE_BYTES then stop_process(ctx); return nil, "PDF tool output exceeds limit" end
      chunks[#chunks + 1] = chunk
    end
    for _ = 1, 4 do
      local read_ok, chunk = pcall(proc.read_stderr, proc, 8192)
      if not read_ok or not chunk or #chunk == 0 then break end
      if #diagnostic < 8192 then diagnostic = (diagnostic .. chunk):sub(1, 8192) end
    end
    if exited ~= nil and drained then break end
    exited = proc:wait(0)
    if system.get_time() - started >= (timeout or TIMEOUT) then stop_process(ctx); return nil, "PDF tool timed out" end
    if exited == nil or not drained then
      pause(drained and 0.01 or 0)
      if ctx.closed then return nil, "closed" end
    end
  until false
  ctx.proc = nil
  return exited, table.concat(chunks), diagnostic
end

local function cli_rotations(ctx)
  if ctx.rotations then return ctx.rotations end
  local rotations = {}
  ctx.rotations = rotations
  local dir = ctx.cli:match("^(.*)[/\\]")
  local bundled = dir and dir .. PATHSEP .. (WINDOWS and "pdfinfo.exe" or "pdfinfo")
  local info = is_file(bundled) and bundled or find_programs("pdfinfo")[1]
  if not info then return rotations end
  local status, output = capture_cli(ctx, { info, "-f", "1", "-l", "2147483647", ctx.path })
  if status == 0 then
    for index, rotation in output:gmatch("Page%s+(%d+)%s+rot:%s*(-?%d+)") do
      rotations[tonumber(index)] = tonumber(rotation) % 360
    end
    -- Some older versions omit the page number for a single-page document.
    if not next(rotations) then
      local rotation = output:match("Page%s+rot:%s*(-?%d+)")
      if rotation then rotations[1] = tonumber(rotation) % 360 end
    end
  end
  return rotations
end

local entities = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }
local function unescape(text)
  return (text:gsub("&([#%w]+);", function(key)
    local value = entities[key]
    if not value and key:sub(1, 1) == "#" then
      local hex = key:sub(2, 2):lower() == "x"
      local cp = tonumber(key:sub(hex and 3 or 2), hex and 16 or 10)
      if cp then value = utf8(cp) end
    end
    return value
  end))
end

local function attribute(attrs, name)
  local raw = attrs:match("%s" .. name .. '="([^"]+)"')
  return raw and tonumber(raw)
end

local function extract_cli(ctx, index)
  local page_no = tostring(index)
  local xml
  while ctx.cli do
    local status, output, diagnostic = capture_cli(ctx, {
      ctx.cli, "-f", page_no, "-l", page_no, "-enc", "UTF-8", "-bbox-layout", "-cropbox", ctx.path, "-",
    })
    if status == nil then return nil, output end
    if status == 0 then xml = output; break end
    -- Xpdf (including Git for Windows' pdftotext.exe) has no positioned
    -- output. Skip it once per context, rather than masking Poppler on PATH.
    if not diagnostic:find("xpdfreader.com", 1, true) or diagnostic:find("-bbox-layout", 1, true) then
      return nil, "pdftotext could not read the page"
    end
    ctx.cli_index = ctx.cli_index + 1
    ctx.cli = ctx.cli_paths[ctx.cli_index]
  end
  if not xml then
    if ctx.backend == "pdftotext" then ctx.backend = nil end
    return nil, "pdftotext does not support positioned text"
  end
  local attrs, page = xml:match("<page(%s[^>]*)>(.-)</page>")
  if not attrs then return nil, "pdftotext did not return a page" end
  local width, height = attribute(attrs, "width"), attribute(attrs, "height")
  if not (width and height and width > 0 and height > 0) then return nil, "invalid pdftotext page geometry" end
  -- Poppler applies /Rotate to glyph coordinates but reports the unrotated
  -- crop dimensions in the XHTML page header. Read the companion metadata once.
  local rotation = cli_rotations(ctx)[index] or 0
  local dir = ({[0]=0, [90]=1, [180]=2, [270]=3})[rotation] or 0
  if ctx.closed then return nil, "closed" end
  if rotation == 90 or rotation == 270 then width, height = height, width end
  local units, count = {}, 0
  for line in page:gmatch("<line%s[^>]*>(.-)</line>") do
    local had_word = false
    for word, text in line:gmatch("<word(%s[^>]*)>(.-)</word>") do
      if text ~= "" then
        if had_word then units[#units + 1] = { text = " " } end
        local x0, y0, x1, y1 = attribute(word, "xMin"), attribute(word, "yMin"),
          attribute(word, "xMax"), attribute(word, "yMax")
        text = unescape(text)
        local unit = box(text, x0 and x0 / width, y0 and y0 / height,
          x1 and x1 / width, y1 and y1 / height)
        if unit.x0 then unit.dir = dir end
        units[#units + 1] = unit
        had_word = true
        count = count + 1
        if count % 512 == 0 then
          pause(0)
          if ctx.closed then return nil, "closed" end
        end
      end
    end
    if had_word then units[#units + 1] = { text = "\n" } end
  end
  return { units = units }
end

local function cache_path(ctx, kind, index)
  if ctx.cache_dir and ctx.signature then
    return ctx.cache_dir .. PATHSEP .. ("pdf-text-%s-%d.cache"):format(kind, index)
  end
end

local function cache_header(ctx)
  return CACHE_VERSION .. #ctx.signature .. ":" .. ctx.signature .. "\n"
end

local function load_cache(ctx, path)
  if not path then return nil end
  local file = io.open(path, "rb")
  if not file then return nil end
  local size = file:seek("end")
  local header = cache_header(ctx)
  local data = size and size >= #header and size <= MAX_PAGE_BYTES and file:seek("set", 0) and file:read(size)
  file:close()
  if not data or #data ~= size or data:sub(1, #header) ~= header then return nil end
  local units, pos = {}, #header + 1
  while pos <= #data do
    local a, b, length, coords = data:find("^(%d+):([^\n]*)\n", pos)
    if not a then return nil end
    length = tonumber(length)
    if not length or length < 1 or length > #data - b then return nil end
    local text = data:sub(b + 1, b + length)
    if coords == "" then
      units[#units + 1] = { text = text }
    else
      local x0, y0, x1, y1, dir, lo, hi = coords:match("^(%S+) (%S+) (%S+) (%S+) ([0-3]) (%S+) (%S+)$")
      local unit = box(text, tonumber(x0), tonumber(y0), tonumber(x1), tonumber(y1))
      if not unit.x0 then return nil end
      unit.dir = tonumber(dir)
      lo, hi = tonumber(lo), tonumber(hi)
      if lo and hi and lo >= 0 and hi <= 1 and lo < hi then unit.hit_lo, unit.hit_hi = lo, hi end
      units[#units + 1] = unit
    end
    pos = b + length + 1
  end
  return { units = units }
end

local function store_cache(ctx, path, page)
  if not path then return end
  local dir = system.get_file_info(ctx.cache_dir)
  if dir then
    if dir.type ~= "dir" then return end
  elseif not common.mkdirp(ctx.cache_dir) then
    return
  end
  local tmp = path .. ".tmp-" .. tostring({}):gsub("[^%w]", "") .. "-" .. tostring(os.time())
  local file = io.open(tmp, "wb")
  if not file then return end
  local ok = file:write(cache_header(ctx))
  for _, unit in ipairs(page.units) do
    if not ok then break end
    local coords = unit.x0 and ("%.9f %.9f %.9f %.9f %d %.9f %.9f"):format(
      unit.x0, unit.y0, unit.x1, unit.y1, unit.dir or 0, unit.hit_lo or 0, unit.hit_hi or 0) or ""
    ok = file:write(tostring(#unit.text), ":", coords, "\n", unit.text)
  end
  local closed = file:close()
  if ok and closed then
    if not os.rename(tmp, path) and WINDOWS then
      os.remove(path)
      os.rename(tmp, path)
    end
  end
  os.remove(tmp)
end

local function extract(ctx, kind, index)
  local path = cache_path(ctx, kind, index)
  local cached = load_cache(ctx, path)
  if cached then return cached end
  local run = kind == "pdfium" and extract_pdfium or extract_cli
  local ok, page, err = pcall(run, ctx, index)
  close_page(ctx)
  stop_process(ctx)
  if not ok then return nil, tostring(page) end
  if page and not ctx.closed then store_cache(ctx, path, page) end
  return page, err
end

function Context:page(index)
  if self.closed then return nil, "closed" end
  if not self.backend then return nil, "no PDF text extractor" end
  if type(index) ~= "number" or index < 1 or index > 0x7fffffff or index ~= math.floor(index) then
    return nil, "page out of range"
  end
  if self.busy then return nil, "PDF text extraction is busy" end
  self.busy = true
  local ok, page, err = pcall(function()
    local result, reason = extract(self, self.backend, index)
    if not result and reason ~= "page out of range" and not self.closed and self.allow_fallback
      and self.backend == "pdfium" then
      if not self.cli_paths then
        self.cli_paths = find_programs("pdftotext", self.cli_override)
        self.cli = self.cli_paths[1]
      end
      if self.cli and not self.closed then
        result, reason = extract(self, "pdftotext", index)
        if result then self.backend = "pdftotext" end
      end
    end
    return result, reason
  end)
  self.busy = false
  if not ok then return nil, tostring(page) end
  return page, err
end

function Context:close()
  if self.closed then return end
  self.closed = true
  stop_process(self)
  close_page(self)
  if self.source_file then self.source_file:close(); self.source_file = nil end
  if self.doc then self.pdfium.FPDF_CloseDocument(self.doc); self.doc = nil end
  self.bytes = nil
end

--- Select a text extractor without reading the PDF or any cached pages.
--- options.backend: "auto" (default), "pdfium", "pdftotext", or "none".
--- options.pdfium_path/pdftotext_path can override discovery; forced modes never fall back.
function pdf_text.open(pdf_path, options)
  options = options or {}
  local mode = options.backend or "auto"
  local api, cli_paths
  local cli_override = options.pdftotext_path or os.getenv("DOCLENS_PDFTOTEXT_PATH")
  if mode == "auto" or mode == "pdfium" then
    api = find_pdfium(options.pdfium_path or os.getenv("DOCLENS_PDFIUM_PATH"))
    pause(0) -- isolate DLL load/initialization from any PDF or CLI work
  end
  if (mode == "auto" and not api) or mode == "pdftotext" then
    cli_paths = find_programs("pdftotext", cli_override)
  end
  local cli = cli_paths and cli_paths[1]
  return setmetatable({
    path = pdf_path, cache_dir = options.cache_dir,
    signature = type(options.signature) == "string" and options.signature or nil,
    backend = api and "pdfium" or cli and "pdftotext" or nil,
    pdfium = api, cli = cli, cli_paths = cli_paths, cli_index = 1, cli_override = cli_override,
    allow_fallback = mode == "auto",
  }, Context)
end

return pdf_text
