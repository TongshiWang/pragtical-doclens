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

---Extract an OOXML zip package into out_dir using OS-native archive tools (tar/unzip).
---Yields cooperatively when invoked from a Pragtical coroutine.
---@param docx_path string
---@param out_dir string
---@return boolean ok
---@return string? err
function parser.unzip(docx_path, out_dir)
  common.mkdirp(out_dir)
  local cmd
  if PLATFORM == "Windows" then
    cmd = { "tar", "-xf", docx_path, "-C", out_dir }
  else
    cmd = { "unzip", "-oq", docx_path, "-d", out_dir }
  end

  local proc, err = process.start(cmd)
  if not proc and PLATFORM ~= "Windows" then
    proc, err = process.start({ "tar", "-xf", docx_path, "-C", out_dir })
  end
  if not proc then
    return false, err or "failed to spawn archive extractor"
  end
  local rc = proc:wait(process.WAIT_INFINITE)
  if rc ~= 0 then
    local stderr = proc.stderr and proc.stderr:read("all") or ""
    return false, string.format("archive extraction failed (exit %s): %s", tostring(rc), stderr)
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

local function collect_plain_text(node)
  local parts = {}
  local function walk(n)
    for _, ch in ipairs(n.children or {}) do
      if type(ch) == "table" then
        if ch.tag == "w:t" or ch.tag == "w:delText" then
          for _, t in ipairs(ch.children or {}) do
            if type(t) == "string" then parts[#parts + 1] = t end
          end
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
  for _, item in ipairs(find_children(container, item_tag)) do
    local id = item.attrs["w:id"]
    local n_id = id and tonumber(id)
    if n_id and n_id > 0 then
      notes[#notes + 1] = {
        id = id,
        author = item.attrs["w:author"],
        text = collect_plain_text(item),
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

  -- Strip mc:Fallback before parsing so alternate shape representations never duplicate text
  doc_xml = doc_xml:gsub("<mc:Fallback>.-</mc:Fallback>", "")
  local root = parse_xml(doc_xml)
  local w_doc = find_child(root, "w:document")
  local body = w_doc and find_child(w_doc, "w:body")
  if not body then
    return nil, "invalid document.xml: missing w:body"
  end

  local lines = {}
  local outline = {}
  local stats = {
    paragraphs = 0,
    tables = 0,
    merged_tables = 0,
    images = 0,
    revisions = 0,
    comments = #comments,
    footnotes = #footnotes,
  }
  local ordered_counters = {}

  local render_para

  local function is_flag_on(rPr, tag)
    local el = find_child(rPr, tag)
    if not el then return false end
    local val = el.attrs["w:val"]
    return val ~= "0" and val ~= "false"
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

    for _, ch in ipairs(r_node.children or {}) do
      if type(ch) == "table" then
        if ch.tag == "w:t" or (is_deleted and ch.tag == "w:delText") then
          for _, s in ipairs(ch.children or {}) do
            if type(s) == "string" then text_buf[#text_buf + 1] = s end
          end
        elseif ch.tag == "w:tab" then
          text_buf[#text_buf + 1] = "  "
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
        elseif ch.tag == "mc:AlternateContent" or ch.tag == "w:drawing" then
          local blip = first_descendant(ch, "a:blip")
          if blip and blip.attrs["r:embed"] then
            local target = rels[blip.attrs["r:embed"]]
            if target and not target:match("^https?://") then
              if not target:match("^word/") then target = "word/" .. target end
              local alt = target:match("([^/\\]+)$") or target
              extra_blocks[#extra_blocks + 1] = string.format("![%s](%s)", alt, target)
              stats.images = stats.images + 1
            end
          end
          local txbx = first_descendant(ch, "w:txbxContent")
          if txbx then
            local box_lines = {}
            for _, bp in ipairs(find_children(txbx, "w:p")) do
              local btxt = render_para(bp, true)
              if btxt ~= "" then box_lines[#box_lines + 1] = "> " .. btxt end
            end
            if #box_lines > 0 then
              extra_blocks[#extra_blocks + 1] = table.concat(box_lines, "\n")
            end
          end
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
    return txt, extra_blocks, has_page_break
  end

  render_para = function(p_node, inline_only)
    local inline_parts = {}
    local post_blocks = {}
    local page_break = false

    local function walk_inline(container)
      for _, ch in ipairs(container.children or {}) do
        if type(ch) == "table" then
          if ch.tag == "w:r" then
            local t, eb, pb = collect_run(ch, false)
            if t ~= "" then inline_parts[#inline_parts + 1] = t end
            for _, b in ipairs(eb) do post_blocks[#post_blocks + 1] = b end
            if pb then page_break = true end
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

    if pPr then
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

    if raw ~= "" then
      if h_lvl then
        ordered_counters = {}
        local clean_title = raw:gsub("%*%*", ""):gsub("%*", ""):gsub("\n", " ")
        local lvl = math.min(h_lvl, 6)
        lines[#lines + 1] = string.rep("#", lvl) .. " " .. clean_title
        lines[#lines + 1] = ""
        outline[#outline + 1] = { level = lvl, title = clean_title }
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

  for _, child in ipairs(body.children or {}) do
    if type(child) == "table" then
      if child.tag == "w:p" then
        render_para(child, false)
      elseif child.tag == "w:tbl" then
        render_table(child)
      end
    end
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
    stats = stats,
  }
end

return parser
