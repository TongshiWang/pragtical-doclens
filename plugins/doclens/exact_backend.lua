-- mod-version:3
local core = require "core"
local common = require "core.common"
local json = require "core.json"

local backend = {}

local CACHE_ROOT = USERDIR .. PATHSEP .. "cache" .. PATHSEP .. "doclens"
local HELPER_PS1 = USERDIR .. "/plugins/doclens/helpers/win_render.ps1"

local function path_hash(str)
  local first, second = 5381, 0
  local key = (PLATFORM == "Windows") and common.normalize_path(str):ulower() or str
  for i = 1, #key do
    local b = key:byte(i)
    first = (first * 33 + b) % 4294967296
    second = (second * 65599 + b) % 4294967296
  end
  return string.format("%08x%08x", first, second)
end

function backend.cache_dir_for(path)
  local norm = common.normalize_path(path)
  local leaf = norm:match("([^/\\]+)$") or norm
  local base = leaf:gsub('[%c<>:"/\\|?* ]', "_")
  if #base > 32 then base = base:sub(1, 32) end
  return CACHE_ROOT .. PATHSEP .. base .. "-" .. path_hash(norm)
end

local function file_signature(path)
  local info = system.get_file_info(path)
  if not info or info.type ~= "file" then return nil end
  return string.format("%s:%s", tostring(info.modified or 0), tostring(info.size or 0))
end

local function read_json(path)
  local fh = io.open(path, "rb")
  if not fh then return nil end
  local raw = fh:read("*a")
  fh:close()
  if not raw or raw == "" then return nil end
  local ok, data = pcall(json.decode, raw)
  if ok and type(data) == "table" then return data end
  return nil
end

local function write_json(path, tbl)
  local dir = common.dirname(path)
  if dir then common.mkdirp(dir) end
  local fh, err = io.open(path, "wb")
  if not fh then return false, err end
  fh:write(json.encode(tbl))
  fh:close()
  return true
end

local function rm_rf(dir)
  local info = system.get_file_info(dir)
  if not info then return end
  if info.type ~= "dir" then
    os.remove(dir)
    return
  end
  for _, name in ipairs(system.list_dir(dir) or {}) do
    rm_rf(dir .. PATHSEP .. name)
  end
  pcall(system.rmdir, dir)
end

function backend.clear_cache()
  rm_rf(CACHE_ROOT)
  common.mkdirp(CACHE_ROOT)
end

local function scale_tag(scale)
  return string.format("%.2f", tonumber(scale) or 1.5):gsub("%.", "_")
end

local function check_pages_exist(pages)
  if type(pages) ~= "table" or #pages == 0 then return false end
  for _, p in ipairs(pages) do
    local info = p.path and system.get_file_info(p.path)
    if not info or info.type ~= "file" then
      return false
    end
  end
  return true
end

local function run_win_helper(job, opts)
  opts = opts or {}
  local job_dir = common.dirname(job.result_file) or CACHE_ROOT
  common.mkdirp(job_dir)
  local job_file = job_dir .. PATHSEP .. "job.json"
  local ok_w, werr = write_json(job_file, job)
  if not ok_w then
    return nil, "failed to write job file: " .. tostring(werr)
  end
  pcall(os.remove, job.result_file)

  local cmd = {
    "powershell.exe",
    "-NoProfile",
    "-NonInteractive",
    "-ExecutionPolicy", "Bypass",
    "-File", HELPER_PS1,
    "-JobFile", job_file,
  }
  local proc, err = process.start(cmd)
  if not proc then
    return nil, err or "failed to spawn powershell.exe"
  end
  if proc.stdin then pcall(proc.stdin.close, proc.stdin) end

  local timeout_sec = (opts.timeout_ms or 120000) / 1000
  local final_res = nil
  if proc.stdout then
    while true do
      local ok_r, line = pcall(proc.stdout.read, proc.stdout, "line", { timeout = timeout_sec, scan = 0.02 })
      if not ok_r then
        return nil, "helper read timeout or error: " .. tostring(line)
      end
      if not line then break end
      line = line:gsub("[\r\n]+$", "")
      if line ~= "" then
        local ok_j, msg = pcall(json.decode, line)
        if ok_j and type(msg) == "table" then
          if msg.event == "done" or msg.ok ~= nil then
            final_res = msg
          elseif msg.event == "page" then
            if opts.on_page then pcall(opts.on_page, msg) end
            if opts.on_progress then pcall(opts.on_progress, msg) end
          elseif msg.event == "stage" then
            if opts.on_progress then pcall(opts.on_progress, msg) end
          end
        end
      end
    end
  end

  local rc = proc:wait(15000)
  local res = final_res or read_json(job.result_file)
  if not res then
    local stderr = proc.stderr and proc.stderr:read("all") or ""
    return nil, string.format("helper failed (exit=%s): %s", tostring(rc), stderr)
  end
  if not res.ok then
    return res, res.error or "conversion failed"
  end
  return res
end

local function find_unix_converter(pref)
  local tools = { "soffice", "libreoffice" }
  if pref == "libreoffice" or pref == "auto" then
    for _, t in ipairs(tools) do
      local proc = process.start({ "which", t })
      if proc and proc:wait(3000) == 0 then
        return t
      end
    end
  end
  return nil
end

local function run_unix_render(path, out_pdf, pages_dir, scale, is_pdf, pref, opts)
  opts = opts or {}
  common.mkdirp(pages_dir)
  local pdf_path = is_pdf and path or out_pdf
  local used_backend = "pdf_native"

  if opts.on_progress then
    pcall(opts.on_progress, { event = "stage", stage = is_pdf and "pdf_ready" or "exporting_pdf", percent = is_pdf and 30 or 20 })
  end

  if not is_pdf then
    local soffice = find_unix_converter(pref or "auto")
    if not soffice then
      return nil, "LibreOffice (soffice) is required for Exact Layout mode on this OS."
    end
    local tmp_out = common.dirname(out_pdf)
    common.mkdirp(tmp_out)
    local p, err = process.start({
      soffice, "--headless", "--norestore", "--convert-to", "pdf", "--outdir", tmp_out, path
    })
    if not p then return nil, err end
    if p:wait(120000) ~= 0 then
      return nil, "LibreOffice PDF conversion failed."
    end
    local produced = tmp_out .. PATHSEP .. common.basename(path):gsub("%.[^.]+$", "") .. ".pdf"
    if produced ~= out_pdf and system.get_file_info(produced) then
      os.remove(out_pdf)
      os.rename(produced, out_pdf)
    end
    used_backend = "libreoffice"
    if opts.on_progress then
      pcall(opts.on_progress, { event = "stage", stage = "pdf_ready", percent = 55 })
    end
  end

  local dpi = tostring(math.floor(96 * (tonumber(scale) or 1.5)))
  local p_ppm = process.start({
    "pdftoppm", "-png", "-r", dpi, pdf_path, pages_dir .. PATHSEP .. "page"
  })
  if not p_ppm or p_ppm:wait(120000) ~= 0 then
    local p_mu = process.start({
      "mutool", "draw", "-F", "png", "-r", dpi, "-o", pages_dir .. PATHSEP .. "page_%d.png", pdf_path
    })
    if not p_mu or p_mu:wait(120000) ~= 0 then
      return nil, "Install poppler-utils (pdftoppm) or mupdf-tools (mutool) to render Exact Layout pages."
    end
  end

  local list = system.list_dir(pages_dir) or {}
  local pngs = {}
  for _, name in ipairs(list) do
    local idx = name:match("(%d+)%.png$")
    if idx then
      pngs[#pngs + 1] = { page = tonumber(idx), path = pages_dir .. PATHSEP .. name }
    end
  end
  table.sort(pngs, function(a, b) return a.page < b.page end)
  return {
    ok = true,
    backend = used_backend,
    pdf_path = pdf_path,
    page_count = #pngs,
    pages = pngs,
  }
end

---Convert & render a document asynchronously inside a coroutine, using disk cache when unchanged.
---@param path string
---@param opts? { scale?: number, backend?: string, force?: boolean, on_progress?: fun(ev:table), on_page?: fun(ev:table) }
---@param callback fun(result?: table, err?: string)
function backend.prepare_exact(path, opts, callback)
  opts = opts or {}
  local sig = file_signature(path)
  if not sig then
    callback(nil, "File does not exist: " .. tostring(path))
    return
  end

  local scale = tonumber(opts.scale) or 1.5
  local pref = opts.backend or "auto"
  local ext = (path:match("%.([^.]+)$") or ""):lower()
  local is_pdf = (ext == "pdf")

  local doc_cache = backend.cache_dir_for(path)
  local stag = scale_tag(scale)
  local pages_dir = doc_cache .. PATHSEP .. "pages_" .. stag
  local meta_file = doc_cache .. PATHSEP .. "meta_" .. stag .. ".json"
  local pdf_meta_file = doc_cache .. PATHSEP .. "pdf_meta.json"
  local out_pdf = is_pdf and path or (doc_cache .. PATHSEP .. "exact.pdf")

  if not opts.force then
    local cached = read_json(meta_file)
    if cached and cached.signature == sig and check_pages_exist(cached.pages) then
      cached.cache_hit = true
      if opts.on_progress then pcall(opts.on_progress, { event = "stage", stage = "cache_hit", percent = 100 }) end
      callback(cached)
      return
    end
  end

  core.add_thread(function()
    local res, err
    if PLATFORM == "Windows" then
      local action = is_pdf and "render_pdf_only" or "export_and_render"
      if not is_pdf and not opts.force then
        local pm = read_json(pdf_meta_file)
        local pinfo = system.get_file_info(out_pdf)
        if pm and pm.signature == sig and pinfo and pinfo.type == "file" then
          action = "render_pdf_only"
        end
      end
      res, err = run_win_helper({
        action = action,
        input_path = is_pdf and path or (action == "render_pdf_only" and out_pdf or path),
        out_pdf = out_pdf,
        pages_dir = pages_dir,
        scale = scale,
        backend = pref,
        result_file = doc_cache .. PATHSEP .. "result.json",
      }, opts)
    else
      res, err = run_unix_render(path, out_pdf, pages_dir, scale, is_pdf, pref, opts)
    end

    if res and res.ok then
      res.signature = sig
      res.scale = scale
      write_json(meta_file, res)
      if not is_pdf and res.pdf_path then
        write_json(pdf_meta_file, { signature = sig, pdf_path = res.pdf_path, backend = res.backend })
      end
      callback(res)
    else
      callback(nil, err or (res and res.error) or "Exact Layout rendering failed")
    end
  end)
end

---Re-render specific pages from the cached high-fidelity PDF at target pixel width for crisp high zoom.
---@param pdf_path string
---@param doc_path string
---@param page_numbers integer[]
---@param target_width number
---@param callback fun(result?: table, err?: string)
function backend.rerender_pages(pdf_path, doc_path, page_numbers, target_width, callback)
  if type(pdf_path) ~= "string" or type(page_numbers) ~= "table" or #page_numbers == 0 then
    callback(nil, "Invalid arguments for page re-render")
    return
  end
  local info = system.get_file_info(pdf_path)
  if not info or info.type ~= "file" then
    callback(nil, "Cached PDF not found: " .. tostring(pdf_path))
    return
  end

  local q_w = math.min(3200, math.max(400, math.floor(((tonumber(target_width) or 1600) + 99) / 100) * 100))
  local zoom_dir = backend.cache_dir_for(doc_path or pdf_path) .. PATHSEP .. "zoom_cache"

  -- Return instant cache hit if all requested zoomed page PNGs already exist
  local cached_pages = {}
  local all_cached = true
  for _, pnum in ipairs(page_numbers) do
    local ppath = string.format("%s%szoom_p%d_w%d.png", zoom_dir, PATHSEP, pnum, q_w)
    local pinfo = system.get_file_info(ppath)
    if pinfo and pinfo.type == "file" then
      cached_pages[#cached_pages + 1] = { page = pnum, path = ppath, width = q_w }
    else
      all_cached = false
      break
    end
  end
  if all_cached and #cached_pages == #page_numbers then
    callback({ ok = true, cache_hit = true, pages = cached_pages })
    return
  end

  core.add_thread(function()
    if PLATFORM == "Windows" then
      local res, err = run_win_helper({
        action = "render_pages",
        input_path = pdf_path,
        pages_dir = zoom_dir,
        pages = page_numbers,
        target_width = q_w,
        result_file = zoom_dir .. PATHSEP .. "zoom_result.json",
      })
      if res and res.ok then
        callback(res)
      else
        callback(nil, err or "High-zoom page re-render failed")
      end
    else
      common.mkdirp(zoom_dir)
      local out_pages = {}
      for _, pnum in ipairs(page_numbers) do
        local out_png = string.format("%s%szoom_p%d_w%d.png", zoom_dir, PATHSEP, pnum, q_w)
        local stem = string.format("%s%stmp_p%d_w%d", zoom_dir, PATHSEP, pnum, q_w)
        local ps = tostring(pnum)
        local ws = tostring(q_w)
        local ok_render = false
        local p_ppm = process.start({
          "pdftoppm", "-png", "-singlefile", "-f", ps, "-l", ps,
          "-scale-to-x", ws, "-scale-to-y", "-1", pdf_path, stem
        })
        if p_ppm and p_ppm:wait(60000) == 0 and system.get_file_info(stem .. ".png") then
          os.remove(out_png)
          os.rename(stem .. ".png", out_png)
          ok_render = true
        else
          local p_mu = process.start({
            "mutool", "draw", "-F", "png", "-w", ws, "-o", out_png, pdf_path, ps
          })
          if p_mu and p_mu:wait(60000) == 0 and system.get_file_info(out_png) then
            ok_render = true
          end
        end
        if ok_render then
          out_pages[#out_pages + 1] = { page = pnum, path = out_png, width = q_w }
        end
      end
      if #out_pages > 0 then
        callback({ ok = true, pages = out_pages })
      else
        callback(nil, "Failed to re-render pages from PDF")
      end
    end
  end)
end

---Convert legacy binary .doc to a cached .docx for Reading Mode, asynchronously.
---@param path string
---@param opts? { backend?: string, force?: boolean }
---@param callback fun(docx_path?: string, err?: string)
function backend.convert_doc_to_docx(path, opts, callback)
  opts = opts or {}
  local sig = file_signature(path)
  if not sig then
    callback(nil, "File does not exist: " .. tostring(path))
    return
  end

  local doc_cache = backend.cache_dir_for(path)
  local out_docx = doc_cache .. PATHSEP .. "converted.docx"
  local meta_file = doc_cache .. PATHSEP .. "docx_meta.json"

  if not opts.force then
    local cached = read_json(meta_file)
    local info = system.get_file_info(out_docx)
    if cached and cached.signature == sig and info and info.type == "file" then
      callback(out_docx)
      return
    end
  end

  core.add_thread(function()
    if PLATFORM == "Windows" then
      local res, err = run_win_helper({
        action = "doc_to_docx",
        input_path = path,
        out_docx = out_docx,
        backend = opts.backend or "auto",
        result_file = doc_cache .. PATHSEP .. "doc_result.json",
      }, opts)
      if res and res.ok then
        write_json(meta_file, { signature = sig, docx_path = out_docx })
        callback(out_docx)
      else
        callback(nil, err or "Failed to convert .doc to .docx")
      end
    else
      local soffice = find_unix_converter(opts.backend or "auto")
      if not soffice then
        callback(nil, "LibreOffice (soffice) is required to convert legacy .doc files.")
        return
      end
      common.mkdirp(doc_cache)
      local p = process.start({
        soffice, "--headless", "--norestore", "--convert-to", "docx", "--outdir", doc_cache, path
      })
      if p and p:wait(120000) == 0 then
        local produced = doc_cache .. PATHSEP .. common.basename(path):gsub("%.[^.]+$", "") .. ".docx"
        if produced ~= out_docx and system.get_file_info(produced) then
          os.remove(out_docx)
          os.rename(produced, out_docx)
        end
        if system.get_file_info(out_docx) then
          write_json(meta_file, { signature = sig, docx_path = out_docx })
          callback(out_docx)
          return
        end
      end
      callback(nil, "LibreOffice .doc to .docx conversion failed.")
    end
  end)
end

return backend
