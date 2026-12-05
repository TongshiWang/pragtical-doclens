-- mod-version:3
local common = require "core.common"

local parser = {}

local MONOSPACE_HINTS = {
  "consolas", "courier", "fira", "jetbrains", "cascadia",
  "menlo", "monaco", "dejavu sans mono", "source code", "monospace"
}

local LOCALIZED_HEADING_PREFIXES = {
  "heading", "标题", "見出し", "제목", "überschrift", "titre", "título", "titolo"
}

local SUPPORTED_MC_URIS = {
  ["http://schemas.openxmlformats.org/wordprocessingml/2006/main"] = true,
  ["http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"] = true,
  ["http://schemas.openxmlformats.org/drawingml/2006/main"] = true,
  ["http://schemas.openxmlformats.org/officeDocument/2006/math"] = true,
  ["http://schemas.microsoft.com/office/word/2010/wordprocessingShape"] = true,
  ["http://schemas.microsoft.com/office/word/2010/wordprocessingGroup"] = true,
  ["http://schemas.microsoft.com/office/word/2010/wordprocessingCanvas"] = true,
  ["http://schemas.openxmlformats.org/drawingml/2006/picture"] = true,
  ["urn:schemas-microsoft-com:vml"] = true,
}

local SUPPORTED_MC_PREFIXES = {
  w = true, wp = true, a = true, m = true,
  wps = true, wpg = true, wpc = true, pic = true, v = true,
}

local NAMED_ENTITIES = {
  amp = "&",
  lt = "<",
  gt = ">",
  quot = '"',
  apos = "'",
  nbsp = " ",
  ndash = "-",
  mdash = "--",
  hellip = "...",
}

local function utf8_from_cp(cp)
  if not cp or cp < 0 or cp > 0x10FFFF then return "" end
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(
      0xC0 + math.floor(cp / 0x40),
      0x80 + (cp % 0x40)
    )
  elseif cp < 0x10000 then
    return string.char(
      0xE0 + math.floor(cp / 0x1000),
      0x80 + (math.floor(cp / 0x40) % 0x40),
      0x80 + (cp % 0x40)
    )
  else
    return string.char(
      0xF0 + math.floor(cp / 0x40000),
      0x80 + (math.floor(cp / 0x1000) % 0x40),
      0x80 + (math.floor(cp / 0x40) % 0x40),
      0x80 + (cp % 0x40)
    )
  end
end

local function decode_xml_entities(s)
  if not s or s == "" then return "" end
  s = s:gsub("&#x([%da-fA-F]+);", function(hex)
    return utf8_from_cp(tonumber(hex, 16))
  end)
  s = s:gsub("&#(%d+);", function(dec)
    return utf8_from_cp(tonumber(dec, 10))
  end)
  s = s:gsub("&(%a+);", function(name)
    return NAMED_ENTITIES[name] or ("&" .. name .. ";")
  end)
  return s
end

local function read_file(path)
  local fh, err = io.open(path, "rb")
  if not fh then return nil, err end
  local data = fh:read("*a")
  fh:close()
  return data
end

---Inspect magic bytes to distinguish plain ZIP OOXML (.docx), OLE (.doc or encrypted .docx), and PDF.
---@param path string
---@return '"docx_zip"'|'"ole"'|'"pdf"'|'"unknown"'
function parser.detect_format(path)
  local fh = io.open(path, "rb")
  if not fh then return "unknown" end
  local hdr = fh:read(8) or ""
  fh:close()
  if hdr:sub(1, 2) == "PK" then
    return "docx_zip"
  elseif hdr:sub(1, 4) == "\xd0\xcf\x11\xe0" then
    return "ole"
  elseif hdr:sub(1, 5) == "%PDF-" then
    return "pdf"
  end
  return "unknown"
end

---Extract an OOXML zip package into out_dir safely using OS-native archive tools.
---Performs pure-Lua Central Directory pre-inspection BEFORE extraction to block
---ZIP Slip path traversal, symlinks/reparse points, and decompression bombs, then
---extracts into a sibling temp directory and atomically replaces out_dir.
---Yields cooperatively when invoked from a Pragtical coroutine.
---@param docx_path string
---@param limits? table
---@return boolean ok
---@return table|string info_or_err
local function read_u16_le(buf, pos)
  local b1, b2 = buf:byte(pos, pos + 1)
  if not b1 or not b2 then return nil end
  return b1 + b2 * 256
end

local function read_u32_le(buf, pos)
  local b1, b2, b3, b4 = buf:byte(pos, pos + 3)
  if not b1 or not b2 or not b3 or not b4 then return nil end
  return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

local function rm_rf(path)
  local info = system.get_file_info(path)
  if not info then return end
  if info.type ~= "dir" then
    pcall(os.remove, path)
    return
  end
  for _, name in ipairs(system.list_dir(path) or {}) do
    rm_rf(path .. PATHSEP .. name)
  end
  pcall(system.rmdir, path)
end

local function is_unsafe_zip_entry_name(raw_name)
  if type(raw_name) ~= "string" or #raw_name == 0 then
    return true, "empty entry name"
  end
  if raw_name:find("\0", 1, true) then
    return true, "NUL byte in entry name"
  end
  local norm = raw_name:gsub("\\", "/")
  if norm:sub(1, 1) == "/" or norm:match("^[%a]:") then
    return true, "absolute path entry: " .. raw_name
  end
  if norm == ".." or norm:match("^%.%./") or norm:match("/%.%./") or norm:match("/%.%.$") then
    return true, "path traversal entry: " .. raw_name
  end
  return false
end

---Inspect a ZIP archive's Central Directory without extracting any files.
---@param zip_path string
---@param limits? { max_entries?: integer, max_total_uncompressed?: integer, max_entry_uncompressed?: integer, max_compression_ratio?: number }
---@return boolean ok
---@return table|string info_or_err
function parser.inspect_zip(zip_path, limits)
  limits = limits or {}
  local max_entries = limits.max_entries or 2000
  local max_total_uncompressed = limits.max_total_uncompressed or (200 * 1024 * 1024)
  local max_entry_uncompressed = limits.max_entry_uncompressed or (64 * 1024 * 1024)
  local max_compression_ratio = limits.max_compression_ratio or 200

  local fh, err = io.open(zip_path, "rb")
  if not fh then
    return false, "cannot open archive: " .. tostring(err)
  end

  local file_size = fh:seek("end")
  if not file_size or file_size < 22 then
    fh:close()
    return false, "archive too small or unreadable"
  end

  local tail_len = math.min(file_size, 65557)
  fh:seek("set", file_size - tail_len)
  local tail = fh:read(tail_len)
  if not tail or #tail < 22 then
    fh:close()
    return false, "failed to read archive trailer"
  end

  local eocd_pos
  for pos = #tail - 21, 1, -1 do
    if tail:byte(pos) == 0x50 and tail:byte(pos + 1) == 0x4B
       and tail:byte(pos + 2) == 0x05 and tail:byte(pos + 3) == 0x06
    then
      local comment_len = read_u16_le(tail, pos + 20)
      if comment_len and (pos + 21 + comment_len == #tail) then
        eocd_pos = pos
        break
      end
    end
  end

  if not eocd_pos then
    fh:close()
    return false, "missing ZIP End of Central Directory record"
  end

  local disk_num = read_u16_le(tail, eocd_pos + 4)
  local cd_disk = read_u16_le(tail, eocd_pos + 6)
  local entries_disk = read_u16_le(tail, eocd_pos + 8)
  local entry_count = read_u16_le(tail, eocd_pos + 10)
  local cd_size = read_u32_le(tail, eocd_pos + 12)
  local cd_offset = read_u32_le(tail, eocd_pos + 16)

  if not (disk_num and cd_disk and entries_disk and entry_count and cd_size and cd_offset) then
    fh:close()
    return false, "corrupt ZIP EOCD header"
  end
  if disk_num ~= 0 or cd_disk ~= 0 or entries_disk ~= entry_count then
    fh:close()
    return false, "multi-disk ZIP archives are not supported"
  end
  if entry_count == 0xFFFF or cd_size == 0xFFFFFFFF or cd_offset == 0xFFFFFFFF then
    fh:close()
    return false, "ZIP64 / oversized archive rejected"
  end
  if entry_count > max_entries then
    fh:close()
    return false, string.format("too many archive entries (%d > %d)", entry_count, max_entries)
  end
  if cd_size > 16 * 1024 * 1024 or cd_offset + cd_size > file_size then
    fh:close()
    return false, "invalid Central Directory bounds"
  end

  fh:seek("set", cd_offset)
  local cd = fh:read(cd_size)
  if not cd or #cd < cd_size then
    fh:close()
    return false, "failed to read ZIP Central Directory"
  end

  local function verify_central_directory()
    local off = 1
    local seen = 0
    local total_uncompressed = 0

    while seen < entry_count do
      if off + 45 > #cd then
        return false, "truncated Central Directory entry"
      end
      if cd:byte(off) ~= 0x50 or cd:byte(off + 1) ~= 0x4B
         or cd:byte(off + 2) ~= 0x01 or cd:byte(off + 3) ~= 0x02
      then
        return false, "invalid Central Directory entry signature"
      end

      local ver_made_by = read_u16_le(cd, off + 4)
      local comp_size = read_u32_le(cd, off + 20)
      local uncomp_size = read_u32_le(cd, off + 24)
      local name_len = read_u16_le(cd, off + 28)
      local extra_len = read_u16_le(cd, off + 30)
      local comment_len = read_u16_le(cd, off + 32)
      local ext_attr = read_u32_le(cd, off + 38)
      local local_header_off = read_u32_le(cd, off + 42)

      if off + 45 + name_len + extra_len + comment_len > #cd then
        return false, "truncated Central Directory variable fields"
      end

      if comp_size == 0xFFFFFFFF or uncomp_size == 0xFFFFFFFF or local_header_off == 0xFFFFFFFF then
        return false, "ZIP64 entry size rejected"
      end

      local raw_name = cd:sub(off + 46, off + 45 + name_len)
      local unsafe, ureason = is_unsafe_zip_entry_name(raw_name)
      if unsafe then
        return false, ureason
      end

      -- Verify Local File Header consistency against Central Directory record
      if not local_header_off or local_header_off + 30 > file_size then
        return false, string.format("invalid Local File Header offset (%s)", raw_name)
      end
      fh:seek("set", local_header_off)
      local lfh = fh:read(30)
      if not lfh or #lfh < 30
         or lfh:byte(1) ~= 0x50 or lfh:byte(2) ~= 0x4B
         or lfh:byte(3) ~= 0x03 or lfh:byte(4) ~= 0x04
      then
        return false, string.format("invalid Local File Header signature (%s)", raw_name)
      end
      local lfh_flags = read_u16_le(lfh, 7)
      local lfh_comp = read_u32_le(lfh, 19)
      local lfh_uncomp = read_u32_le(lfh, 23)
      local lfh_name_len = read_u16_le(lfh, 27)
      if not lfh_flags or not lfh_comp or not lfh_uncomp or not lfh_name_len
         or local_header_off + 30 + lfh_name_len > file_size
      then
        return false, string.format("corrupt Local File Header (%s)", raw_name)
      end
      local lfh_name = lfh_name_len > 0 and (fh:read(lfh_name_len) or "") or ""
      if lfh_name ~= raw_name then
        return false, string.format("Local File Header filename mismatch (%s vs %s)", raw_name, lfh_name)
      end
      local has_data_descriptor = (math.floor(lfh_flags / 8) % 2) == 1
      if not has_data_descriptor and (lfh_comp ~= comp_size or lfh_uncomp ~= uncomp_size) then
        return false, string.format("Local File Header size mismatch (%s)", raw_name)
      end

      local host_os = math.floor(ver_made_by / 256)
      if host_os == 3 then
        local unix_mode = math.floor(ext_attr / 65536) % 65536
        local ftype = math.floor(unix_mode / 4096)
        if ftype == 10 or ftype == 1 or ftype == 2 or ftype == 6 or ftype == 12 then
          return false, string.format("symlink or special file rejected (%s)", raw_name)
        end
      elseif host_os == 0 or host_os == 10 or host_os == 14 then
        if (ext_attr % 2048) >= 1024 then
          return false, string.format("reparse point / symlink rejected (%s)", raw_name)
        end
      end

      if uncomp_size > max_entry_uncompressed then
        return false, string.format("entry exceeds max uncompressed size (%s: %d bytes)", raw_name, uncomp_size)
      end
      total_uncompressed = total_uncompressed + uncomp_size
      if total_uncompressed > max_total_uncompressed then
        return false, string.format("archive uncompressed size exceeds limit (%d bytes)", total_uncompressed)
      end
      if uncomp_size > 1024 * 1024 then
        if comp_size == 0 or (uncomp_size / comp_size) > max_compression_ratio then
          return false, string.format("suspicious compression ratio rejected (%s)", raw_name)
        end
      end

      seen = seen + 1
      off = off + 46 + name_len + extra_len + comment_len
    end

    return true, {
      entries = seen,
      total_uncompressed = total_uncompressed,
    }
  end

  local ok_cd, res_cd = verify_central_directory()
  fh:close()
  return ok_cd, res_cd
end

local function audit_extracted_dir(root_dir, limits)
  limits = limits or {}
  local max_entries = limits.max_entries or 2000
  local max_total = limits.max_total_uncompressed or (200 * 1024 * 1024)
  local max_entry = limits.max_entry_uncompressed or (64 * 1024 * 1024)
  local norm_root = common.normalize_path(root_dir)
  local file_count = 0
  local total_bytes = 0

  local function walk_dir(dir)
    for _, name in ipairs(system.list_dir(dir) or {}) do
      if name == "" or name == "." or name == ".." or name:find("\0", 1, true) then
        return false, "invalid extracted directory entry: " .. tostring(name)
      end
      local full = dir .. PATHSEP .. name
      local norm_full = common.normalize_path(full)
      if not norm_full or not common.path_belongs_to(norm_full, norm_root) then
        return false, "extracted path escapes cache directory: " .. tostring(full)
      end
      local info = system.get_file_info(full)
      if not info or (info.type ~= "file" and info.type ~= "dir") then
        return false, "non-regular file rejected after extraction: " .. tostring(full)
      end
      file_count = file_count + 1
      if file_count > max_entries then
        return false, string.format("extracted entry count exceeds limit (%d > %d)", file_count, max_entries)
      end
      if info.type == "file" then
        local sz = tonumber(info.size) or 0
        if sz > max_entry then
          return false, string.format("extracted file exceeds size limit (%s: %d bytes)", name, sz)
        end
        total_bytes = total_bytes + sz
        if total_bytes > max_total then
          return false, string.format("extracted archive size exceeds limit (%d bytes)", total_bytes)
        end
      else
        local ok_sub, serr = walk_dir(full)
        if not ok_sub then return false, serr end
      end
    end
    return true
  end

  local ok_w, werr = walk_dir(root_dir)
  if not ok_w then return false, werr end
  return true, { entries = file_count, total_bytes = total_bytes }
end

---Extract an OOXML ZIP package using unzip or a ZIP-capable libarchive tar
---after Central Directory security validation and via an atomic temp directory swap.
---@param docx_path string
---@param out_dir string
---@param limits? table
---@return boolean ok
---@return string? err
function parser.unzip(docx_path, out_dir, limits)
  local ok_ins, ins_err = parser.inspect_zip(docx_path, limits)
  if not ok_ins then
    return false, "Security check failed: " .. tostring(ins_err)
  end

  if PLATFORM == "Windows" then
    out_dir = (out_dir:gsub("/", "\\"))
  end

  local parent = common.dirname(out_dir)
  if parent then common.mkdirp(parent) end

  local tmp_dir = string.format(
    "%s.tmp_%d_%d",
    out_dir,
    math.floor((system.get_time() or 0) * 1000) % 1000000,
    math.random(1000, 9999)
  )
  rm_rf(tmp_dir)
  common.mkdirp(tmp_dir)

  local function drain_proc_stderr(proc, into, max_bytes)
    if not proc or type(proc.read_stderr) ~= "function" then return end
    local cap = max_bytes or 65536
    local total = 0
    for _, s in ipairs(into) do total = total + #s end
    for _ = 1, 64 do
      if total >= cap then break end
      local ok_e, chunk = pcall(proc.read_stderr, proc, 4096)
      if ok_e and type(chunk) == "string" and #chunk > 0 then
        into[#into + 1] = chunk
        total = total + #chunk
      else
        break
      end
    end
  end

  local proc_opts = {
    stdin = process.REDIRECT_DISCARD,
    stdout = process.REDIRECT_DISCARD,
    stderr = process.REDIRECT_PIPE,
  }
  local cmd
  if PLATFORM == "Windows" then
    local win_src = docx_path:gsub("/", "\\")
    cmd = { "tar", "-xf", win_src, "-C", tmp_dir }
  else
    cmd = { "unzip", "-oq", docx_path, "-d", tmp_dir }
  end

  local proc, err = process.start(cmd, proc_opts)
  if not proc and PLATFORM ~= "Windows" then
    -- GNU tar cannot extract ZIP. Only try the explicitly ZIP-capable binary.
    proc, err = process.start({ "bsdtar", "-xf", docx_path, "-C", tmp_dir }, proc_opts)
  end
  if not proc then
    rm_rf(tmp_dir)
    if PLATFORM ~= "Windows" then return false, "Install unzip or bsdtar to extract Office ZIP documents." end
    return false, err or "failed to spawn archive extractor"
  end
  local timeout_sec = (limits and tonumber(limits.timeout_sec)) or 30
  local deadline = system.get_time() + timeout_sec
  local err_chunks = {}
  local rc
  while true do
    drain_proc_stderr(proc, err_chunks, 65536)
    rc = proc:wait(0)
    if rc ~= nil then
      break
    end
    if system.get_time() >= deadline then
      pcall(proc.kill, proc)
      pcall(proc.wait, proc, 500)
      rm_rf(tmp_dir)
      return false, "archive extraction timed out"
    end
    local in_co = coroutine.running() ~= nil
    if in_co and (not coroutine.isyieldable or coroutine.isyieldable()) then
      coroutine.yield(0.01)
    else
      system.sleep(0.01)
    end
  end
  if rc ~= 0 then
    drain_proc_stderr(proc, err_chunks, 65536)
    if #err_chunks == 0 and proc.stderr and type(proc.stderr.read) == "function" then
      for _ = 1, 16 do
        local ok_e, chunk = pcall(proc.stderr.read, proc.stderr, 4096)
        if ok_e and type(chunk) == "string" and #chunk > 0 then
          err_chunks[#err_chunks + 1] = chunk
        else
          break
        end
      end
    end
    local stderr = table.concat(err_chunks)
    rm_rf(tmp_dir)
    return false, string.format("archive extraction failed (exit %s): %s", tostring(rc), stderr)
  end

  local ok_aud, aud_err = audit_extracted_dir(tmp_dir, limits)
  if not ok_aud then
    rm_rf(tmp_dir)
    return false, "Post-extraction security check failed: " .. tostring(aud_err)
  end

  rm_rf(out_dir)
  local ok_mv, mv_err = os.rename(tmp_dir, out_dir)
  if not ok_mv then
    if coroutine.isyieldable() then
      coroutine.yield(0.05)
      rm_rf(out_dir)
      ok_mv, mv_err = os.rename(tmp_dir, out_dir)
    end
    if not ok_mv then
      rm_rf(tmp_dir)
      return false, "failed to move extracted cache into place: " .. tostring(mv_err)
    end
  end
  return true
end

local function parse_attrs(attr_str)
  local attrs = {}
  for k, _, v in attr_str:gmatch("([%w_:.-]+)%s*=%s*([\"'])(.-)%2") do
    attrs[k] = decode_xml_entities(v)
  end
  return attrs
end

local function parse_xml(xml)
  local stack = { { tag = "__root", attrs = {}, children = {} } }
  local pos = 1
  local len = #xml
  while pos <= len do
    local lt = xml:find("<", pos, true)
    if not lt then
      local tail = xml:sub(pos)
      if tail ~= "" then
        local cur = stack[#stack].children
        cur[#cur + 1] = decode_xml_entities(tail)
      end
      break
    end
    if lt > pos then
      local cur = stack[#stack].children
      cur[#cur + 1] = decode_xml_entities(xml:sub(pos, lt - 1))
    end
    if xml:sub(lt, lt + 3) == "<!--" then
      local cend = xml:find("-->", lt + 4, true)
      pos = cend and (cend + 3) or (len + 1)
    elseif xml:sub(lt, lt + 1) == "<?" then
      local qend = xml:find("?>", lt + 2, true)
      pos = qend and (qend + 2) or (len + 1)
    elseif xml:sub(lt, lt + 8) == "<![CDATA[" then
      local cend = xml:find("]]>", lt + 9, true)
      if cend then
        local cur = stack[#stack].children
        cur[#cur + 1] = xml:sub(lt + 9, cend - 1)
        pos = cend + 3
      else
        break
      end
    else
      local gt = xml:find(">", lt + 1, true)
      if not gt then break end
      local inner = xml:sub(lt + 1, gt - 1)
      if inner:sub(1, 1) == "/" then
        local close_tag = inner:sub(2):match("^%s*([%w_:.-]+)")
        if #stack > 1 then
          if stack[#stack].tag == close_tag then
            table.remove(stack)
          else
            -- unwind gracefully if malformed nesting occurs
            for i = #stack, 2, -1 do
              if stack[i].tag == close_tag then
                for j = #stack, i, -1 do
                  table.remove(stack, j)
                end
                break
              end
            end
          end
        end
      else
        local self_close = inner:sub(-1) == "/"
        if self_close then inner = inner:sub(1, -2) end
        local tag, rest = inner:match("^([%w_:.-]+)(.*)$")
        if tag then
          local node = { tag = tag, attrs = parse_attrs(rest or ""), children = {} }
          local parent_ch = stack[#stack].children
          parent_ch[#parent_ch + 1] = node
          if not self_close then
            stack[#stack + 1] = node
          end
        end
      end
      pos = gt + 1
    end
  end
  return stack[1]
end

local function find_child(node, tag)
  for _, ch in ipairs(node.children or {}) do
    if type(ch) == "table" and ch.tag == tag then return ch end
  end
end

local function find_children(node, tag)
  local out = {}
  for _, ch in ipairs(node.children or {}) do
    if type(ch) == "table" and ch.tag == tag then out[#out + 1] = ch end
  end
  return out
end

local function first_descendant(node, tag)
  for _, ch in ipairs(node.children or {}) do
    if type(ch) == "table" then
      if ch.tag == tag then return ch end
      local d = first_descendant(ch, tag)
      if d then return d end
    end
  end
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function match_localized_heading(name)
  if not name or name == "" then return nil end
  local low = name:lower()
  for _, pfx in ipairs(LOCALIZED_HEADING_PREFIXES) do
    local s, e = low:find(pfx, 1, true)
    if s == 1 then
      local rest = low:sub(e + 1):gsub("%s+", "")
      local num = rest:match("^(%d)$")
      if num then return tonumber(num) end
    end
  end
  return nil
end

local function is_code_style_name(name)
  if not name then return false end
  local low = name:lower()
  return low:find("code", 1, true) ~= nil
    or low:find("verbatim", 1, true) ~= nil
    or low:find("source", 1, true) ~= nil
    or low:find("代码", 1, true) ~= nil
end

local function is_mono_font(font_name)
  if not font_name then return false end
  local low = font_name:lower()
  for _, hint in ipairs(MONOSPACE_HINTS) do
    if low:find(hint, 1, true) then return true end
  end
  return false
end

local function parse_styles(path)
  local xml = read_file(path)
  if not xml then return {}, {}, {} end
  local root = parse_xml(xml)
  local styles_node = find_child(root, "w:styles")
  if not styles_node then return {}, {}, {} end

  local direct_ol, based_on, names, style_num = {}, {}, {}, {}
  for _, st in ipairs(find_children(styles_node, "w:style")) do
    local stype = st.attrs["w:type"] or "paragraph"
    local sid = st.attrs["w:styleId"]
    if sid and (stype == "paragraph" or stype == "character") then
      local nm = find_child(st, "w:name")
      names[sid] = (nm and nm.attrs["w:val"]) or sid
      local bo = find_child(st, "w:basedOn")
      if bo and bo.attrs["w:val"] then based_on[sid] = bo.attrs["w:val"] end
      local pPr = find_child(st, "w:pPr")
      if pPr then
        local ol = find_child(pPr, "w:outlineLvl")
        if ol and ol.attrs["w:val"] then
          direct_ol[sid] = tonumber(ol.attrs["w:val"])
        end
        local np = find_child(pPr, "w:numPr")
        if np then
          local nid = find_child(np, "w:numId")
          local ilvl = find_child(np, "w:ilvl")
          if nid and nid.attrs["w:val"] then
            style_num[sid] = {
              numId = nid.attrs["w:val"],
              ilvl = tonumber(ilvl and ilvl.attrs["w:val"]) or 0
            }
          end
        end
      end
    end
  end

  local heading_levels, code_styles = {}, {}
  for sid, disp in pairs(names) do
    local h = match_localized_heading(sid) or match_localized_heading(disp)
    if h then
      heading_levels[sid] = h
    else
      local cur, seen = sid, {}
      while cur and not seen[cur] do
        seen[cur] = true
        if direct_ol[cur] ~= nil then
          if direct_ol[cur] >= 0 and direct_ol[cur] <= 8 then
            heading_levels[sid] = direct_ol[cur] + 1
          end
          break
        end
        cur = based_on[cur]
      end
    end
    if is_code_style_name(sid) or is_code_style_name(disp) then
      code_styles[sid] = true
    end
  end

  return heading_levels, code_styles, style_num
end

local function parse_numbering(path)
  local xml = read_file(path)
  if not xml then return {} end
  local root = parse_xml(xml)
  local num_root = find_child(root, "w:numbering")
  if not num_root then return {} end

  local abstracts = {}
  for _, ab in ipairs(find_children(num_root, "w:abstractNum")) do
    local aid = ab.attrs["w:abstractNumId"]
    if aid then
      local lvls = {}
      for _, lvl in ipairs(find_children(ab, "w:lvl")) do
        local idx = tonumber(lvl.attrs["w:ilvl"]) or 0
        local nf = find_child(lvl, "w:numFmt")
        local fmt = nf and nf.attrs["w:val"] or "decimal"
        lvls[idx] = fmt
      end
      abstracts[aid] = lvls
    end
  end

  local num_map = {}
  for _, num in ipairs(find_children(num_root, "w:num")) do
    local nid = num.attrs["w:numId"]
    local abr = find_child(num, "w:abstractNumId")
    local aid = abr and abr.attrs["w:val"]
    if nid and aid and abstracts[aid] then
      num_map[nid] = abstracts[aid]
    end
  end
  return num_map
end

local function parse_rels(path)
  local xml = read_file(path)
  local rels = {}
  if not xml then return rels end
  local root = parse_xml(xml)
  local rn = find_child(root, "Relationships")
  if not rn then return rels end
  for _, rel in ipairs(find_children(rn, "Relationship")) do
    if rel.attrs.Id and rel.attrs.Target then
      rels[rel.attrs.Id] = rel.attrs.Target
    end
  end
  return rels
end

local function extract_xmlns_map(node, base)
  local map = {}
  if base then
    for k, v in pairs(base) do map[k] = v end
  end
  if type(node) == "table" and type(node.attrs) == "table" then
    for k, v in pairs(node.attrs) do
      local pfx = k:match("^xmlns:([%w_.-]+)$")
      if pfx then
        map[pfx] = v
      end
    end
  end
  return map
end

local function choice_requires_supported(ch_node, ns_map)
  if type(ch_node) ~= "table" or type(ch_node.attrs) ~= "table" then
    return false
  end
  local req = ch_node.attrs["Requires"]
  if type(req) ~= "string" or req:match("^%s*$") then
    return false
  end
  local local_ns = extract_xmlns_map(ch_node, ns_map)
  for pfx in req:gmatch("%S+") do
    local uri = local_ns[pfx]
    if uri then
      if not SUPPORTED_MC_URIS[uri] then
        return false
      end
    else
      if not SUPPORTED_MC_PREFIXES[pfx] then
        return false
      end
    end
  end
  return true
end

local function branch_has_extractable_content(branch)
  if type(branch) ~= "table" then return false end
  local blip = first_descendant(branch, "a:blip")
  if blip and blip.attrs["r:embed"] then return true end
  local vml = first_descendant(branch, "v:imagedata")
  if vml and (vml.attrs["r:id"] or vml.attrs["o:relid"]) then return true end
  if first_descendant(branch, "w:txbxContent") then return true end
  if first_descendant(branch, "w:t") or first_descendant(branch, "w:delText") then return true end
  if first_descendant(branch, "w:tbl") then return true end
  if first_descendant(branch, "m:oMath") or first_descendant(branch, "m:oMathPara") then return true end
  return false
end

local function select_alternate_content(ac_node, ns_map)
  local local_ns = extract_xmlns_map(ac_node, ns_map)
  local choices = find_children(ac_node, "mc:Choice")
  local fallback = find_child(ac_node, "mc:Fallback")
  local first_supported
  for _, ch in ipairs(choices) do
    if choice_requires_supported(ch, local_ns) then
      if branch_has_extractable_content(ch) then
        return ch
      end
      first_supported = first_supported or ch
    end
  end
  return fallback or first_supported
end

local function collect_omml_preview(math_node)
  local parts = {}
  local function walk_m(n)
    if type(n) ~= "table" then return end
    if n.tag == "m:t" then
      for _, s in ipairs(n.children or {}) do
        if type(s) == "string" then parts[#parts + 1] = s end
      end
      return
    elseif n.tag == "m:f" then
      local num = find_child(n, "m:num")
      local den = find_child(n, "m:den")
      if num then walk_m(num) end
      parts[#parts + 1] = "/"
      if den then walk_m(den) end
      return
    elseif n.tag == "m:sup" then
      parts[#parts + 1] = "^"
    elseif n.tag == "m:sub" then
      parts[#parts + 1] = "_"
    end
    for _, ch in ipairs(n.children or {}) do
      if type(ch) == "table" then walk_m(ch) end
    end
  end
  walk_m(math_node)
  local txt = trim(table.concat(parts):gsub("%s+", " "))
  if #txt > 120 then
    local n = 117
    while n > 0 do
      local b = txt:byte(n + 1)
      if b and b >= 0x80 and b < 0xC0 then
        n = n - 1
      else
        break
      end
    end
    txt = txt:sub(1, n) .. "..."
  end
  return txt
end

local function collect_plain_text(node, ns_map)
  local parts = {}
  local function walk(n)
    for _, ch in ipairs(n.children or {}) do
      if type(ch) == "table" then
        if ch.tag == "w:t" or ch.tag == "w:delText" then
          for _, t in ipairs(ch.children or {}) do
            if type(t) == "string" then parts[#parts + 1] = t end
          end
        elseif ch.tag == "mc:AlternateContent" then
          local chosen = select_alternate_content(ch, ns_map)
          if chosen then walk(chosen) end
        elseif ch.tag ~= "mc:Fallback" then
          walk(ch)
        end
      end
    end
  end
  walk(node)
  return trim(table.concat(parts))
end

local function parse_notes(path, item_tag)
  local xml = read_file(path)
  local notes = {}
  if not xml then return notes end
  local root = parse_xml(xml)
  local container = find_child(root, item_tag == "w:footnote" and "w:footnotes" or "w:comments")
  if not container then return notes end
  local ns_map = extract_xmlns_map(container)
  for _, item in ipairs(find_children(container, item_tag)) do
    local id = item.attrs["w:id"]
    local n_id = id and tonumber(id)
    if n_id and n_id > 0 then
      notes[#notes + 1] = {
        id = id,
        author = item.attrs["w:author"],
        text = collect_plain_text(item, ns_map),
      }
    end
  end
  return notes
end

---Convert an unpacked OOXML directory into Markdown + structural outline metadata.
---@param unpacked_dir string
---@param opts? { show_revisions?: boolean }
---@return table? result
---@return string? err
function parser.unpacked_to_markdown(unpacked_dir, opts)
  opts = opts or {}
  local show_revisions = opts.show_revisions == true

  local doc_xml, err = read_file(unpacked_dir .. "/word/document.xml")
  if not doc_xml then
    return nil, "missing word/document.xml: " .. tostring(err)
  end

  local heading_levels, code_styles, style_num = parse_styles(unpacked_dir .. "/word/styles.xml")
  local num_map = parse_numbering(unpacked_dir .. "/word/numbering.xml")
  local rels = parse_rels(unpacked_dir .. "/word/_rels/document.xml.rels")
  local footnotes = parse_notes(unpacked_dir .. "/word/footnotes.xml", "w:footnote")
  local comments = parse_notes(unpacked_dir .. "/word/comments.xml", "w:comment")

  local root = parse_xml(doc_xml)
  local w_doc = find_child(root, "w:document")
  local body = w_doc and find_child(w_doc, "w:body")
  if not body then
    return nil, "invalid document.xml: missing w:body"
  end
  local doc_ns = extract_xmlns_map(w_doc)

  local lines = {}
  local outline = {}
  local toc_titles = {}
  local stats = {
    paragraphs = 0,
    tables = 0,
    merged_tables = 0,
    images = 0,
    revisions = 0,
    equations = 0,
    complex_objects = 0,
    comments = #comments,
    footnotes = #footnotes,
  }
  local ordered_counters = {}
  local emitted_block_formula_notice = false
  local page_hint = 1
  local last_break_explicit = false

  local render_para

  local function is_flag_on(rPr, tag)
    local el = find_child(rPr, tag)
    if not el then return false end
    local val = el.attrs["w:val"]
    return val ~= "0" and val ~= "false"
  end

  local function extract_visual_node(vnode, extra_blocks)
    local target_node = vnode
    if vnode.tag == "mc:AlternateContent" then
      target_node = select_alternate_content(vnode, doc_ns)
      if not target_node then return end
    end

    local extracted = false
    local blip = first_descendant(target_node, "a:blip")
    local rel_id = blip and blip.attrs["r:embed"]
    if not rel_id then
      local vml = first_descendant(target_node, "v:imagedata")
      rel_id = vml and (vml.attrs["r:id"] or vml.attrs["o:relid"])
    end
    if rel_id then
      local target = rels[rel_id]
      if target and not target:match("^https?://") then
        if not target:match("^word/") then target = "word/" .. target end
        local alt = target:match("([^/\\]+)$") or target
        extra_blocks[#extra_blocks + 1] = string.format("![%s](%s)", alt, target)
        stats.images = stats.images + 1
        extracted = true
      end
    end

    local txbx = first_descendant(target_node, "w:txbxContent")
    if txbx then
      local box_lines = {}
      for _, bp in ipairs(find_children(txbx, "w:p")) do
        local btxt = render_para(bp, true)
        if btxt ~= "" then box_lines[#box_lines + 1] = "> " .. btxt end
      end
      if #box_lines > 0 then
        extra_blocks[#extra_blocks + 1] = table.concat(box_lines, "\n")
        extracted = true
      end
    end

    local has_complex = first_descendant(target_node, "c:chart") ~= nil
      or first_descendant(target_node, "cx:chart") ~= nil
      or first_descendant(target_node, "dgm:relIds") ~= nil
      or first_descendant(target_node, "o:OLEObject") ~= nil
      or target_node.tag == "w:object"
    if has_complex or (not extracted and (target_node.tag == "w:drawing" or vnode.tag == "w:drawing" or vnode.tag == "w:pict")) then
      stats.complex_objects = stats.complex_objects + 1
      extra_blocks[#extra_blocks + 1] = "> [Complex visual object (chart/SmartArt/shape) — switch to **Exact Layout** mode (`Ctrl+Shift+M`) to view accurately]"
    end
  end

  local function collect_run(r_node, is_deleted)
    local rPr = find_child(r_node, "w:rPr")
    local bold = rPr and is_flag_on(rPr, "w:b")
    local italic = rPr and is_flag_on(rPr, "w:i")
    local strike = rPr and is_flag_on(rPr, "w:strike")
    local rstyle_el = rPr and find_child(rPr, "w:rStyle")
    local rfonts_el = rPr and find_child(rPr, "w:rFonts")
    local is_code = (rstyle_el and code_styles[rstyle_el.attrs["w:val"] or ""])
      or (rfonts_el and is_mono_font(rfonts_el.attrs["w:ascii"] or rfonts_el.attrs["w:hAnsi"]))

    local text_buf = {}
    local extra_blocks = {}
    local has_page_break = false
    local rendered_pb = false
    local toc_ref = false

    for _, ch in ipairs(r_node.children or {}) do
      if type(ch) == "table" then
        if ch.tag == "w:t" or (is_deleted and ch.tag == "w:delText") then
          for _, s in ipairs(ch.children or {}) do
            if type(s) == "string" then text_buf[#text_buf + 1] = s end
          end
        elseif ch.tag == "w:tab" then
          text_buf[#text_buf + 1] = "  "
        elseif ch.tag == "w:instrText" then
          local code = ch.children and ch.children[1]
          toc_ref = toc_ref or type(code) == "string" and code:upper():match("^%s*PAGEREF%s+_TOC") ~= nil
        elseif ch.tag == "w:lastRenderedPageBreak" then
          rendered_pb = true
        elseif ch.tag == "w:br" then
          local btype = ch.attrs["w:type"]
          if btype == "page" then
            has_page_break = true
          elseif btype ~= "column" then
            text_buf[#text_buf + 1] = "  \n"
          end
        elseif ch.tag == "w:cr" then
          text_buf[#text_buf + 1] = "  \n"
        elseif ch.tag == "w:noBreakHyphen" then
          text_buf[#text_buf + 1] = "-"
        elseif ch.tag == "w:footnoteReference" and ch.attrs["w:id"] then
          if show_revisions then
            text_buf[#text_buf + 1] = string.format("[fn:%s]", ch.attrs["w:id"])
          end
        elseif ch.tag == "w:endnoteReference" and ch.attrs["w:id"] then
          if show_revisions then
            text_buf[#text_buf + 1] = string.format("[en:%s]", ch.attrs["w:id"])
          end
        elseif ch.tag == "w:commentReference" and ch.attrs["w:id"] then
          if show_revisions then
            text_buf[#text_buf + 1] = string.format("[c%s]", ch.attrs["w:id"])
          end
        elseif ch.tag == "mc:AlternateContent" or ch.tag == "w:drawing" or ch.tag == "w:pict" or ch.tag == "w:object" then
          extract_visual_node(ch, extra_blocks)
        end
      end
    end

    local txt = table.concat(text_buf)
    if txt ~= "" and not is_deleted then
      if is_code and not txt:find("`", 1, true) and not txt:find("\n", 1, true) then
        txt = "`" .. txt .. "`"
      else
        local lead = txt:match("^(%s*)") or ""
        local trail = txt:match("(%s*)$") or ""
        local core_txt = txt:sub(#lead + 1, #txt - #trail)
        if core_txt ~= "" then
          if bold and italic then
            core_txt = "***" .. core_txt .. "***"
          elseif bold then
            core_txt = "**" .. core_txt .. "**"
          elseif italic then
            core_txt = "*" .. core_txt .. "*"
          end
          if strike then
            core_txt = "~~" .. core_txt .. "~~"
          end
          txt = lead .. core_txt .. trail
        end
      end
    end
    return txt, extra_blocks, has_page_break, rendered_pb, toc_ref
  end

  render_para = function(p_node, inline_only)
    local inline_parts = {}
    local post_blocks = {}
    local page_break = false
    local rendered_break = false

    local function walk_inline(container)
      for _, ch in ipairs(container.children or {}) do
        if type(ch) == "table" then
          if ch.tag == "w:r" then
            local t, eb, pb, rpb, toc_ref = collect_run(ch, false)
            if toc_ref and not inline_only and #toc_titles < 256 then
              local title = trim(table.concat(inline_parts)):gsub("[%*`_]+", "")
              if title ~= "" then toc_titles[#toc_titles + 1] = title end
            end
            if t ~= "" then inline_parts[#inline_parts + 1] = t end
            for _, b in ipairs(eb) do post_blocks[#post_blocks + 1] = b end
            if pb then page_break = true end
            if rpb then rendered_break = true end
          elseif ch.tag == "w:ins" then
            stats.revisions = stats.revisions + 1
            local ins_buf = {}
            for _, r in ipairs(find_children(ch, "w:r")) do
              local t = collect_run(r, false)
              if t ~= "" then ins_buf[#ins_buf + 1] = t end
            end
            local joined = table.concat(ins_buf)
            if joined ~= "" then
              inline_parts[#inline_parts + 1] = show_revisions and ("{++" .. joined .. "++}") or joined
            end
          elseif ch.tag == "w:del" then
            stats.revisions = stats.revisions + 1
            if show_revisions then
              local del_buf = {}
              for _, r in ipairs(find_children(ch, "w:r")) do
                local t = collect_run(r, true)
                if t ~= "" then del_buf[#del_buf + 1] = t end
              end
              local joined = table.concat(del_buf)
              if joined ~= "" then
                inline_parts[#inline_parts + 1] = "{--" .. joined .. "--}"
              end
            end
          elseif ch.tag == "w:hyperlink" then
            local link_buf = {}
            for _, r in ipairs(find_children(ch, "w:r")) do
              local t = collect_run(r, false)
              if t ~= "" then link_buf[#link_buf + 1] = t end
            end
            local label = table.concat(link_buf)
            local target = ch.attrs["r:id"] and rels[ch.attrs["r:id"]]
            local anchor = ch.attrs["w:anchor"]
            local url = target or (anchor and ("#" .. anchor)) or ""
            if label ~= "" and url ~= "" then
              inline_parts[#inline_parts + 1] = string.format("[%s](%s)", label, url)
            elseif label ~= "" then
              inline_parts[#inline_parts + 1] = label
            end
          elseif ch.tag == "m:oMath" then
            stats.equations = stats.equations + 1
            local preview = collect_omml_preview(ch)
            inline_parts[#inline_parts + 1] = preview ~= ""
              and string.format("`[Formula: %s]`", preview)
              or "`[Formula]`"
          elseif ch.tag == "m:oMathPara" then
            stats.equations = stats.equations + 1
            emitted_block_formula_notice = true
            local preview = collect_omml_preview(ch)
            post_blocks[#post_blocks + 1] = string.format(
              "> Formula (Reading Mode approximation — press `Ctrl+Shift+M` for Exact Layout): `%s`",
              preview ~= "" and preview or "math expression"
            )
          elseif ch.tag == "mc:AlternateContent" then
            local chosen = select_alternate_content(ch, doc_ns)
            if chosen then
              if first_descendant(chosen, "w:r") or first_descendant(chosen, "m:oMath") or first_descendant(chosen, "m:oMathPara") then
                walk_inline(chosen)
              else
                extract_visual_node(chosen, post_blocks)
              end
            end
          elseif ch.tag == "w:drawing" or ch.tag == "w:pict" or ch.tag == "w:object" then
            extract_visual_node(ch, post_blocks)
          elseif ch.tag == "w:smartTag" or ch.tag == "w:sdt" or ch.tag == "w:sdtContent" then
            walk_inline(ch)
          end
        end
      end
    end

    walk_inline(p_node)
    local raw = trim(table.concat(inline_parts))
    if inline_only then
      return raw
    end

    stats.paragraphs = stats.paragraphs + 1

    local pPr = find_child(p_node, "w:pPr")
    local sid
    local h_lvl
    local list_prefix
    local has_page_break_before = false

    if pPr then
      local pbb = find_child(pPr, "w:pageBreakBefore")
      if pbb then
        local val = pbb.attrs["w:val"]
        has_page_break_before = (val ~= "0" and val ~= "false")
      end

      local ps = find_child(pPr, "w:pStyle")
      sid = ps and ps.attrs["w:val"]

      local ol = find_child(pPr, "w:outlineLvl")
      if ol and ol.attrs["w:val"] then
        local v = tonumber(ol.attrs["w:val"])
        if v and v >= 0 and v <= 8 then h_lvl = v + 1 end
      elseif sid then
        h_lvl = heading_levels[sid]
      end

      if not h_lvl then
        local np = find_child(pPr, "w:numPr")
        local nid_el = np and find_child(np, "w:numId")
        local ilvl_el = np and find_child(np, "w:ilvl")
        local numId = nid_el and nid_el.attrs["w:val"] or (sid and style_num[sid] and style_num[sid].numId)
        local ilvl = tonumber(ilvl_el and ilvl_el.attrs["w:val"]) or (sid and style_num[sid] and style_num[sid].ilvl) or 0
        if numId and numId ~= "0" then
          local fmt = num_map[numId] and num_map[numId][ilvl] or "bullet"
          local indent = string.rep("  ", math.min(ilvl, 4))
          if fmt == "bullet" or fmt == "none" then
            list_prefix = indent .. "- "
          else
            local key = numId .. ":" .. tostring(ilvl)
            ordered_counters[key] = (ordered_counters[key] or 0) + 1
            list_prefix = indent .. tostring(ordered_counters[key]) .. ". "
          end
        end
      end
    end

    if has_page_break_before then
      page_hint = page_hint + 1
      last_break_explicit = true
    elseif rendered_break and not last_break_explicit then
      page_hint = page_hint + 1
      last_break_explicit = false
    end
    if raw ~= "" and not has_page_break_before then
      last_break_explicit = false
    end

    if raw ~= "" then
      if h_lvl then
        ordered_counters = {}
        local clean_title = raw:gsub("%*%*", ""):gsub("%*", ""):gsub("\n", " ")
        local lvl = math.min(h_lvl, 6)
        local md_line = #lines + 1
        lines[#lines + 1] = string.rep("#", lvl) .. " " .. clean_title
        lines[#lines + 1] = ""
        outline[#outline + 1] = {
          level = lvl,
          title = clean_title,
          page_hint = page_hint,
          md_line = md_line,
        }
      elseif sid and code_styles[sid] then
        ordered_counters = {}
        lines[#lines + 1] = "```\n" .. raw .. "\n```"
        lines[#lines + 1] = ""
      elseif list_prefix then
        lines[#lines + 1] = list_prefix .. raw:gsub("\n", " ")
        lines[#lines + 1] = ""
      else
        ordered_counters = {}
        lines[#lines + 1] = raw
        lines[#lines + 1] = ""
      end
    end

    for _, b in ipairs(post_blocks) do
      lines[#lines + 1] = b
      lines[#lines + 1] = ""
    end

    if page_break then
      page_hint = page_hint + 1
      last_break_explicit = true
      lines[#lines + 1] = "---"
      lines[#lines + 1] = ""
    end
  end

  local function render_table(tbl_node)
    stats.tables = stats.tables + 1
    local has_merge = first_descendant(tbl_node, "w:gridSpan") ~= nil
      or first_descendant(tbl_node, "w:vMerge") ~= nil
      or first_descendant(tbl_node, "w:tbl") ~= nil
    if has_merge then
      stats.merged_tables = stats.merged_tables + 1
      lines[#lines + 1] = "> Notice: This table contains merged cells or nested tables. Switch to **Exact Layout** mode (`Ctrl+Shift+M`) for exact geometry."
      lines[#lines + 1] = ""
    end

    local rows = find_children(tbl_node, "w:tr")
    local max_cols = 0
    local grid = {}
    for _, tr in ipairs(rows) do
      local row_cells = {}
      for _, tc in ipairs(find_children(tr, "w:tc")) do
        local cell_parts = {}
        for _, p in ipairs(find_children(tc, "w:p")) do
          local t = render_para(p, true)
          if t ~= "" then cell_parts[#cell_parts + 1] = t end
        end
        local cell_txt = table.concat(cell_parts, " "):gsub("|", "\\|"):gsub("\n", " ")
        local span = 1
        local tcPr = find_child(tc, "w:tcPr")
        local gs = tcPr and find_child(tcPr, "w:gridSpan")
        if gs and gs.attrs["w:val"] then
          span = math.max(1, tonumber(gs.attrs["w:val"]) or 1)
        end
        row_cells[#row_cells + 1] = cell_txt
        for _ = 2, span do
          row_cells[#row_cells + 1] = ""
        end
      end
      if #row_cells > max_cols then max_cols = #row_cells end
      grid[#grid + 1] = row_cells
    end

    if max_cols == 0 or #grid == 0 then return end
    for r_i, row in ipairs(grid) do
      while #row < max_cols do row[#row + 1] = "" end
      lines[#lines + 1] = "| " .. table.concat(row, " | ") .. " |"
      if r_i == 1 then
        local sep = {}
        for c = 1, max_cols do sep[c] = "---" end
        lines[#lines + 1] = "| " .. table.concat(sep, " | ") .. " |"
      end
    end
    lines[#lines + 1] = ""
  end

  local function render_body_node(child)
    if type(child) ~= "table" then return end
    if child.tag == "w:p" then
      render_para(child, false)
    elseif child.tag == "w:tbl" then
      render_table(child)
    elseif child.tag == "mc:AlternateContent" then
      local chosen = select_alternate_content(child, doc_ns)
      if chosen then
        for _, sub in ipairs(chosen.children or {}) do
          render_body_node(sub)
        end
      end
    elseif child.tag == "w:sdt" then
      local content = find_child(child, "w:sdtContent")
      if content then
        for _, sub in ipairs(content.children or {}) do
          render_body_node(sub)
        end
      end
    elseif child.tag == "m:oMathPara" or child.tag == "m:oMath" then
      stats.equations = stats.equations + 1
      emitted_block_formula_notice = true
      local preview = collect_omml_preview(child)
      lines[#lines + 1] = string.format(
        "> Formula (Reading Mode approximation — press `Ctrl+Shift+M` for Exact Layout): `%s`",
        preview ~= "" and preview or "math expression"
      )
      lines[#lines + 1] = ""
    end
  end

  for _, child in ipairs(body.children or {}) do
    render_body_node(child)
  end

  if stats.equations > 0 and not emitted_block_formula_notice then
    lines[#lines + 1] = string.format(
      "> Note: This document contains %d formula(s) approximated in Reading Mode. Switch to **Exact Layout** (`Ctrl+Shift+M`) for native typography.",
      stats.equations
    )
    lines[#lines + 1] = ""
  end

  if show_revisions and (#comments > 0 or #footnotes > 0) then
    lines[#lines + 1] = "---"
    lines[#lines + 1] = ""
    lines[#lines + 1] = "## Comments & Footnotes"
    lines[#lines + 1] = ""
    for _, c in ipairs(comments) do
      lines[#lines + 1] = string.format("- **[c%s] %s**: %s", c.id, c.author or "Reviewer", c.text)
    end
    for _, f in ipairs(footnotes) do
      lines[#lines + 1] = string.format("- **[fn:%s]**: %s", f.id, f.text)
    end
    lines[#lines + 1] = ""
  end

  local md = table.concat(lines, "\n")
  if trim(md) == "" then
    md = "*Document appears empty (or contains only unsupported floating/vector objects). Try switching to Exact Layout mode.*"
  end

  return {
    markdown = md,
    outline = outline,
    toc_titles = toc_titles,
    stats = stats,
  }
end

parser.read_file = read_file
parser.parse_xml = parse_xml
parser.parse_rels = parse_rels
parser.find_child = find_child
parser.find_children = find_children
parser.first_descendant = first_descendant
parser.trim = trim

return parser
