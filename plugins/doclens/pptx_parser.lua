-- mod-version:3
local common = require "core.common"
local docx_parser = require "plugins.doclens.docx_parser"

local parser = {}

local read_file = docx_parser.read_file
local parse_xml = docx_parser.parse_xml
local find_child = docx_parser.find_child
local find_children = docx_parser.find_children
local first_descendant = docx_parser.first_descendant
local trim = docx_parser.trim

local function parse_rels_typed(path)
  local xml = read_file(path)
  local rels = {}
  if not xml then return rels end
  local root = parse_xml(xml)
  local rn = find_child(root, "Relationships")
  if not rn then return rels end
  for _, rel in ipairs(find_children(rn, "Relationship")) do
    if rel.attrs.Id and rel.attrs.Target then
      rels[rel.attrs.Id] = {
        target = rel.attrs.Target,
        type = rel.attrs.Type or "",
      }
    end
  end
  return rels
end

local function normalize_rel_parts(joined)
  local segs = {}
  for part in joined:gmatch("[^/\\]+") do
    if part == ".." then
      if #segs == 0 then return nil end
      segs[#segs] = nil
    elseif part ~= "." and part ~= "" then
      segs[#segs + 1] = part
    end
  end
  return table.concat(segs, "/")
end

local function resolve_ooxml_target(unpacked_dir, base_rel_dir, target)
  if type(target) ~= "string" or target == "" then return nil end
  if target:match("^[%a][%w+.-]*:") then return nil end
  local combined
  if target:sub(1, 1) == "/" then
    combined = target:sub(2)
  elseif base_rel_dir and base_rel_dir ~= "" then
    combined = base_rel_dir .. "/" .. target
  else
    combined = target
  end
  local rel = normalize_rel_parts(combined)
  if not rel or rel == "" then return nil end
  local norm_root = common.normalize_path(unpacked_dir)
  local abs = common.normalize_path(norm_root .. PATHSEP .. rel)
  if not abs or not common.path_belongs_to(abs, norm_root) then
    return nil
  end
  return rel
end

local function extract_run_text(r_node)
  local buf = {}
  for _, ch in ipairs(r_node.children or {}) do
    if type(ch) == "table" and ch.tag == "a:t" then
      for _, s in ipairs(ch.children or {}) do
        if type(s) == "string" then buf[#buf + 1] = s end
      end
    end
  end
  local txt = table.concat(buf)
  if txt == "" then return "" end
  local rPr = find_child(r_node, "a:rPr")
  if rPr then
    local b = rPr.attrs["b"] == "1" or rPr.attrs["b"] == "true"
    local it = rPr.attrs["i"] == "1" or rPr.attrs["i"] == "true"
    if b or it then
      local lead = txt:match("^(%s*)") or ""
      local trail = txt:match("(%s*)$") or ""
      local core_txt = txt:sub(#lead + 1, #txt - #trail)
      if core_txt ~= "" then
        if b and it then
          core_txt = "***" .. core_txt .. "***"
        elseif b then
          core_txt = "**" .. core_txt .. "**"
        else
          core_txt = "*" .. core_txt .. "*"
        end
        txt = lead .. core_txt .. trail
      end
    end
  end
  return txt
end

local function extract_txbody_lines(txBody, as_bullets)
  if not txBody then return {} end
  local out = {}
  for _, p in ipairs(find_children(txBody, "a:p")) do
    local parts = {}
    for _, ch in ipairs(p.children or {}) do
      if type(ch) == "table" then
        if ch.tag == "a:r" then
          local t = extract_run_text(ch)
          if t ~= "" then parts[#parts + 1] = t end
        elseif ch.tag == "a:fld" then
          local t_el = find_child(ch, "a:t")
          if t_el then
            for _, s in ipairs(t_el.children or {}) do
              if type(s) == "string" then parts[#parts + 1] = s end
            end
          end
        elseif ch.tag == "a:br" then
          parts[#parts + 1] = " "
        end
      end
    end
    local raw = trim(table.concat(parts)):gsub("\r", " "):gsub("\n+", " ")
    if raw ~= "" then
      local pPr = find_child(p, "a:pPr")
      local lvl = tonumber(pPr and pPr.attrs["lvl"]) or 0
      local has_bu_none = pPr and find_child(pPr, "a:buNone") ~= nil
      local has_bu = pPr and (find_child(pPr, "a:buChar") ~= nil or find_child(pPr, "a:buAutoNum") ~= nil or lvl > 0)
      if as_bullets and not has_bu_none and (has_bu or lvl == 0) then
        local indent = string.rep("  ", math.min(math.max(0, lvl), 4))
        out[#out + 1] = { text = indent .. "- " .. raw, is_list = true }
      else
        out[#out + 1] = { text = raw, is_list = false }
      end
    end
  end
  return out
end

local function extract_txbody_plain(txBody)
  if not txBody then return "" end
  local parts = {}
  for _, p in ipairs(find_children(txBody, "a:p")) do
    local pbuf = {}
    for _, ch in ipairs(p.children or {}) do
      if type(ch) == "table" then
        if ch.tag == "a:r" then
          for _, t_el in ipairs(find_children(ch, "a:t")) do
            for _, s in ipairs(t_el.children or {}) do
              if type(s) == "string" then pbuf[#pbuf + 1] = s end
            end
          end
        elseif ch.tag == "a:fld" then
          local t_el = find_child(ch, "a:t")
          if t_el then
            for _, s in ipairs(t_el.children or {}) do
              if type(s) == "string" then pbuf[#pbuf + 1] = s end
            end
          end
        end
      end
    end
    local txt = trim(table.concat(pbuf))
    if txt ~= "" then parts[#parts + 1] = txt end
  end
  return trim(table.concat(parts, " ")):gsub("%s+", " ")
end

local function extract_table_md(tbl_node)
  local rows = find_children(tbl_node, "a:tr")
  if #rows == 0 then return nil end
  local grid = {}
  local max_cols = 0
  for _, tr in ipairs(rows) do
    local r = {}
    for _, tc in ipairs(find_children(tr, "a:tc")) do
      local tx = find_child(tc, "a:txBody")
      local cell_txt = tx and extract_txbody_plain(tx) or ""
      cell_txt = cell_txt:gsub("|", "\\|"):gsub("\n", " ")
      r[#r + 1] = cell_txt
    end
    if #r > max_cols then max_cols = #r end
    grid[#grid + 1] = r
  end
  if max_cols == 0 or #grid == 0 then return nil end
  local md_rows = {}
  for i, row in ipairs(grid) do
    while #row < max_cols do row[#row + 1] = "" end
    md_rows[#md_rows + 1] = "| " .. table.concat(row, " | ") .. " |"
    if i == 1 then
      local sep = {}
      for c = 1, max_cols do sep[c] = "---" end
      md_rows[#md_rows + 1] = "| " .. table.concat(sep, " | ") .. " |"
    end
  end
  return table.concat(md_rows, "\n")
end

---Parse unpacked OOXML presentation (.pptx / .ppsx) into Markdown with slide outline,
---embedded images, tables, complex object notices, and speaker notes.
---@param unpacked_dir string
---@param opts? { show_revisions?: boolean }
---@return table? result
---@return string? err
function parser.unpacked_to_markdown(unpacked_dir, opts)
  opts = opts or {}
  local pres_xml = read_file(unpacked_dir .. "/ppt/presentation.xml")
  if not pres_xml then
    return nil, "missing ppt/presentation.xml"
  end

  local pres_root = parse_xml(pres_xml)
  local p_pres = find_child(pres_root, "p:presentation")
  if not p_pres then
    return nil, "invalid ppt/presentation.xml: missing p:presentation"
  end

  local pres_rels = parse_rels_typed(unpacked_dir .. "/ppt/_rels/presentation.xml.rels")
  local slide_paths = {}
  local sld_lst = find_child(p_pres, "p:sldIdLst")
  if sld_lst then
    for _, sid in ipairs(find_children(sld_lst, "p:sldId")) do
      local rid = sid.attrs["r:id"]
      local r = rid and pres_rels[rid]
      if r and r.target then
        local rel = resolve_ooxml_target(unpacked_dir, "ppt", r.target)
        if rel then slide_paths[#slide_paths + 1] = rel end
      end
    end
  end

  if #slide_paths == 0 then
    local entries = system.list_dir(unpacked_dir .. "/ppt/slides") or {}
    local numbered = {}
    for _, name in ipairs(entries) do
      local n = name:match("^slide(%d+)%.xml$")
      if n then
        numbered[#numbered + 1] = { n = tonumber(n), path = "ppt/slides/" .. name }
      end
    end
    table.sort(numbered, function(a, b) return a.n < b.n end)
    for _, it in ipairs(numbered) do
      slide_paths[#slide_paths + 1] = it.path
    end
  end

  if #slide_paths == 0 then
    return nil, "No slides found in presentation."
  end

  local lines = {}
  local outline = {}
  local stats = {
    slides = #slide_paths,
    paragraphs = 0,
    tables = 0,
    images = 0,
    notes = 0,
    complex_objects = 0,
  }

  for s_idx, slide_rel in ipairs(slide_paths) do
    local s_xml = read_file(unpacked_dir .. "/" .. slide_rel)
    local slide_dir = slide_rel:match("^(.*)/[^/]+$") or "ppt/slides"
    local slide_file = slide_rel:match("([^/]+)$") or ""
    local rels_path = unpacked_dir .. "/" .. slide_dir .. "/_rels/" .. slide_file .. ".rels"
    local slide_rels = parse_rels_typed(rels_path)

    local slide_title = nil
    local body_blocks = {}

    if s_xml then
      local s_root = parse_xml(s_xml)
      local p_sld = find_child(s_root, "p:sld")
      local cSld = p_sld and find_child(p_sld, "p:cSld")
      local spTree = cSld and find_child(cSld, "p:spTree")

      local function walk_sp_tree(container)
        if not container then return end
        for _, ch in ipairs(container.children or {}) do
          if type(ch) == "table" then
            if ch.tag == "p:sp" then
              local nvSpPr = find_child(ch, "p:nvSpPr")
              local nvPr = nvSpPr and find_child(nvSpPr, "p:nvPr")
              local ph = nvPr and find_child(nvPr, "p:ph")
              local ph_type = ph and ph.attrs["type"] or ""
              local skip = (ph_type == "sldNum" or ph_type == "ftr" or ph_type == "dt" or ph_type == "hdr")
              if not skip then
                local txBody = find_child(ch, "p:txBody")
                if txBody then
                  if (ph_type == "title" or ph_type == "ctrTitle") and not slide_title then
                    local t = extract_txbody_plain(txBody)
                    if t ~= "" then slide_title = t end
                  else
                    local para_lines = extract_txbody_lines(txBody, true)
                    for _, pl in ipairs(para_lines) do
                      stats.paragraphs = stats.paragraphs + 1
                      body_blocks[#body_blocks + 1] = pl.text
                    end
                  end
                end
              end
            elseif ch.tag == "p:pic" then
              local blip = first_descendant(ch, "a:blip")
              local rid = blip and blip.attrs["r:embed"]
              local r = rid and slide_rels[rid]
              if r and r.target then
                local rel_img = resolve_ooxml_target(unpacked_dir, slide_dir, r.target)
                if rel_img then
                  local alt = rel_img:match("([^/]+)$") or rel_img
                  body_blocks[#body_blocks + 1] = string.format("![%s](%s)", alt, rel_img)
                  stats.images = stats.images + 1
                end
              end
            elseif ch.tag == "p:graphicFrame" then
              local tbl = first_descendant(ch, "a:tbl")
              if tbl then
                local tmd = extract_table_md(tbl)
                if tmd then
                  stats.tables = stats.tables + 1
                  body_blocks[#body_blocks + 1] = tmd
                end
              else
                local has_complex = first_descendant(ch, "c:chart") ~= nil
                  or first_descendant(ch, "cx:chart") ~= nil
                  or first_descendant(ch, "dgm:relIds") ~= nil
                  or first_descendant(ch, "p:oleObj") ~= nil
                if has_complex then
                  stats.complex_objects = stats.complex_objects + 1
                  body_blocks[#body_blocks + 1] = "> [Slide chart/SmartArt/embedded object — switch to **Exact Layout** (`Ctrl+Shift+M`) for full fidelity]"
                end
              end
            elseif ch.tag == "p:grpSp" then
              walk_sp_tree(ch)
            end
          end
        end
      end

      walk_sp_tree(spTree)
    end

    -- Extract Speaker Notes for this slide if linked in .rels
    local note_texts = {}
    for _, rel in pairs(slide_rels) do
      if type(rel.type) == "string" and rel.type:lower():find("notesslide", 1, true) then
        local note_rel = resolve_ooxml_target(unpacked_dir, slide_dir, rel.target)
        if note_rel then
          local n_xml = read_file(unpacked_dir .. "/" .. note_rel)
          if n_xml then
            local n_root = parse_xml(n_xml)
            local p_notes = find_child(n_root, "p:notes")
            local ncSld = p_notes and find_child(p_notes, "p:cSld")
            local nTree = ncSld and find_child(ncSld, "p:spTree")
            if nTree then
              for _, sp in ipairs(find_children(nTree, "p:sp")) do
                local nvSpPr = find_child(sp, "p:nvSpPr")
                local nvPr = nvSpPr and find_child(nvSpPr, "p:nvPr")
                local ph = nvPr and find_child(nvPr, "p:ph")
                local pt = ph and ph.attrs["type"] or ""
                if pt ~= "sldImg" and pt ~= "sldNum" and pt ~= "hdr" and pt ~= "ftr" and pt ~= "dt" then
                  local txBody = find_child(sp, "p:txBody")
                  if txBody then
                    local t = extract_txbody_plain(txBody)
                    if t ~= "" then note_texts[#note_texts + 1] = t end
                  end
                end
              end
            end
          end
        end
      end
    end

    local heading = (slide_title and slide_title ~= "")
      and string.format("Slide %d: %s", s_idx, slide_title)
      or string.format("Slide %d", s_idx)
    local md_line = #lines + 1
    lines[#lines + 1] = "## " .. heading
    lines[#lines + 1] = ""
    outline[#outline + 1] = {
      level = 2,
      title = heading,
      page_hint = s_idx,
      md_line = md_line,
    }

    if #body_blocks == 0 and #note_texts == 0 then
      lines[#lines + 1] = "*Visual slide — switch to **Exact Layout** (`Ctrl+Shift+M`) for full slide layout.*"
      lines[#lines + 1] = ""
    else
      for _, b in ipairs(body_blocks) do
        lines[#lines + 1] = b
        lines[#lines + 1] = ""
      end
    end

    if #note_texts > 0 then
      stats.notes = stats.notes + 1
      lines[#lines + 1] = "> **Speaker Notes:** " .. table.concat(note_texts, " ")
      lines[#lines + 1] = ""
    end

    if s_idx < #slide_paths then
      lines[#lines + 1] = "---"
      lines[#lines + 1] = ""
    end
  end

  local md = trim(table.concat(lines, "\n")) .. "\n"
  return {
    markdown = md,
    outline = outline,
    stats = stats,
  }
end

return parser
