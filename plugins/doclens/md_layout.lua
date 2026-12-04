-- mod-version:3
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local MarkdownView = require "core.markdownview"

local md_layout = {}

local ASYNC_LAYOUT_THRESHOLD = 64 * 1024
local PARSE_YIELD_INTERVAL = 0.003

local function make_style_color(key, fallback)
  return {
    __markdown_style_color = true,
    kind = "style",
    key = key,
    fallback = fallback,
  }
end

local function make_syntax_color(key, fallback)
  return {
    __markdown_style_color = true,
    kind = "syntax",
    key = key,
    fallback = fallback,
  }
end

local COLOR_TEXT = make_style_color("text")
local COLOR_ACCENT = make_style_color("accent", COLOR_TEXT)
local COLOR_DIM = make_style_color("dim", COLOR_TEXT)
local COLOR_BACKGROUND = make_style_color("background")
local COLOR_BACKGROUND2 = make_style_color("background2", COLOR_BACKGROUND)
local COLOR_DIVIDER = make_style_color("divider")
local COLOR_LINK = make_syntax_color("function", COLOR_ACCENT)

local resolve_color = MarkdownView.resolve_color or function(c) return c end

local function get_metrics()
  local scale = SCALE or 1
  local line_height = config.line_height or 1.2
  local border = math.max(style.divider_size or 1, 1)
  local pad_x = style.padding and style.padding.x or common.round(10 * scale)
  local pad_y = style.padding and style.padding.y or common.round(6 * scale)
  return {
    scale = scale,
    line_height = line_height,
    block_spacing = pad_y,
    table_border = border,
    cell_pad_x = pad_x,
    cell_pad_y = math.max(common.round(pad_y / 2), 1),
    inline_code_pad_y = common.round(1 * scale),
    list_indent = common.round(18 * scale),
    quote_offset = math.max((style.divider_size or 1) * 2, common.round(4 * scale)) + pad_x,
  }
end

local function can_yield_layout()
  local thread, is_main = coroutine.running()
  return thread and not is_main
end

local function maybe_yield(state)
  if not (state and state.yieldable) then
    return
  end
  local now = system.get_time()
  if now < (state.next_yield_time or 0) then
    return
  end
  state.next_yield_time = now + PARSE_YIELD_INTERVAL
  coroutine.yield(0)
end

---Bounds-checked pure-Lua UTF-8 character decoder.
---@param text string
---@param i integer
---@return string? ch
---@return integer? cp
---@return integer? next_i
local function next_utf8(text, i)
  local len = #text
  if i > len then
    return nil
  end
  local b1 = text:byte(i)
  if b1 < 0x80 then
    return text:sub(i, i), b1, i + 1
  elseif b1 >= 0xC2 and b1 <= 0xDF and i + 1 <= len then
    local b2 = text:byte(i + 1)
    if b2 >= 0x80 and b2 <= 0xBF then
      return text:sub(i, i + 1), (b1 - 0xC0) * 64 + (b2 - 0x80), i + 2
    end
  elseif b1 >= 0xE0 and b1 <= 0xEF and i + 2 <= len then
    local b2, b3 = text:byte(i + 1, i + 2)
    if b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF then
      local cp = ((b1 - 0xE0) * 64 + (b2 - 0x80)) * 64 + (b3 - 0x80)
      return text:sub(i, i + 2), cp, i + 3
    end
  elseif b1 >= 0xF0 and b1 <= 0xF4 and i + 3 <= len then
    local b2, b3, b4 = text:byte(i + 1, i + 3)
    if b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF then
      local cp = (((b1 - 0xF0) * 64 + (b2 - 0x80)) * 64 + (b3 - 0x80)) * 64 + (b4 - 0x80)
      return text:sub(i, i + 3), cp, i + 4
    end
  end
  return text:sub(i, i), b1, i + 1
end

local function iter_graphemes(text)
  if type(utf8extra) == "table" and type(utf8extra.grapheme_indices) == "function" then
    local ok, it = pcall(common.utf8_graphemes, text)
    if ok and type(it) == "function" then
      return it
    end
  end
  local i = 1
  return function()
    local ch, _, ni = next_utf8(text, i)
    if ch then
      i = ni
      return ch
    end
  end
end

local function is_cjk_or_breakable_symbol(cp)
  if not cp then return false end
  if (cp >= 0x2E80 and cp <= 0x9FFF)
    or (cp >= 0xAC00 and cp <= 0xD7AF)
    or (cp >= 0xF900 and cp <= 0xFAFF)
    or (cp >= 0xFE10 and cp <= 0xFE6F)
    or (cp >= 0xFF00 and cp <= 0xFFEF)
    or (cp >= 0x20000 and cp <= 0x2FA1F)
  then
    return true
  end
  return cp == 0x2014 -- em dash —
    or cp == 0x2026 -- ellipsis …
    or (cp >= 0x2190 and cp <= 0x2193) -- arrows ← ↑ → ↓
    or cp == 0x00B7 -- middle dot ·
    or cp == 0x2022 -- bullet •
    or cp == 0x201C or cp == 0x201D -- “ ”
    or cp == 0x2018 or cp == 0x2019 -- ‘ ’
end

local NO_LINE_START = {
  ["、"] = true, ["。"] = true, ["，"] = true, ["．"] = true, ["："] = true, ["；"] = true,
  ["！"] = true, ["？"] = true, ["）"] = true, ["〉"] = true, ["》"] = true, ["」"] = true,
  ["』"] = true, ["】"] = true, ["〕"] = true, ["〗"] = true, ["”"] = true, ["’"] = true,
  ["…"] = true, ["—"] = true, ["·"] = true, ["％"] = true, ["℃"] = true,
  [","] = true, ["."] = true, ["!"] = true, ["?"] = true, [":"] = true, [";"] = true,
  [")"] = true, ["]"] = true, ["}"] = true, ["%"] = true, ["/"] = true,
}

local NO_LINE_END = {
  ["（"] = true, ["〈"] = true, ["《"] = true, ["「"] = true, ["『"] = true,
  ["【"] = true, ["〔"] = true, ["〖"] = true, ["“"] = true, ["‘"] = true,
  ["("] = true, ["["] = true, ["{"] = true,
}

local BREAK_SEPARATORS = {
  ["/"] = true, ["-"] = true, ["_"] = true, ["."] = true, ["?"] = true,
  ["&"] = true, ["="] = true, [":"] = true, [";"] = true, [","] = true,
  ["+"] = true, ["\\"] = true,
}

---Split raw text into wrap-friendly pieces respecting spaces, CJK boundaries, and kinsoku.
---@param text string
---@return table[] pieces Array of `{ text = string, is_space = boolean }`
function md_layout.tokenize_text_for_wrap(text)
  if not text or text == "" then
    return {}
  end

  local raw_units = {}
  local len = #text
  local i = 1
  local prev_kind = "start" -- "start" | "space" | "cjk" | "ascii"

  while i <= len do
    local ch, cp, ni = next_utf8(text, i)
    if not ch then break end

    if cp < 128 and ch:match("%s") then
      local j = ni
      while j <= len do
        local b = text:byte(j)
        if b < 128 and string.char(b):match("%s") then
          j = j + 1
        else
          break
        end
      end
      raw_units[#raw_units + 1] = { text = text:sub(i, j - 1), is_space = true }
      prev_kind = "space"
      i = j
    elseif is_cjk_or_breakable_symbol(cp) then
      raw_units[#raw_units + 1] = { text = ch, is_space = false }
      prev_kind = "cjk"
      i = ni
    elseif cp >= 128 and (NO_LINE_START[ch] or NO_LINE_END[ch]) then
      raw_units[#raw_units + 1] = { text = ch, is_space = false }
      prev_kind = "cjk"
      i = ni
    elseif NO_LINE_END[ch] and prev_kind ~= "ascii" then
      raw_units[#raw_units + 1] = { text = ch, is_space = false }
      prev_kind = "cjk"
      i = ni
    elseif NO_LINE_START[ch] and prev_kind == "cjk" then
      raw_units[#raw_units + 1] = { text = ch, is_space = false }
      prev_kind = "cjk"
      i = ni
    else
      -- Contiguous ASCII/Latin word, number, or path token
      local j = ni
      while j <= len do
        local nc, ncp, nni = next_utf8(text, j)
        if not nc then break end
        if (ncp < 128 and nc:match("%s")) or is_cjk_or_breakable_symbol(ncp) then
          break
        end
        j = nni
      end
      raw_units[#raw_units + 1] = { text = text:sub(i, j - 1), is_space = false }
      prev_kind = "ascii"
      i = j
    end
  end

  -- Pass 1: NO_LINE_END attaches forward to the following non-space unit (capped at 3 leading openers)
  local forward = {}
  local pending_prefix = ""
  local pending_len = 0
  for _, u in ipairs(raw_units) do
    if u.is_space then
      if pending_prefix ~= "" then
        forward[#forward + 1] = { text = pending_prefix, is_space = false, punct_count = 0 }
        pending_prefix = ""
        pending_len = 0
      end
      forward[#forward + 1] = u
    elseif NO_LINE_END[u.text] and pending_len < 3 then
      pending_prefix = pending_prefix .. u.text
      pending_len = pending_len + 1
    else
      if pending_prefix ~= "" then
        forward[#forward + 1] = { text = pending_prefix .. u.text, is_space = false, punct_count = 0 }
        pending_prefix = ""
        pending_len = 0
      else
        u.punct_count = 0
        forward[#forward + 1] = u
      end
    end
  end
  if pending_prefix ~= "" then
    forward[#forward + 1] = { text = pending_prefix, is_space = false, punct_count = 0 }
  end

  -- Pass 2: NO_LINE_START attaches backward onto the preceding non-space unit (capped at 3 trailing punct chars)
  local merged = {}
  for _, u in ipairs(forward) do
    local prev = merged[#merged]
    if not u.is_space
      and NO_LINE_START[u.text]
      and prev
      and not prev.is_space
      and (prev.punct_count or 0) < 3
    then
      prev.text = prev.text .. u.text
      prev.punct_count = (prev.punct_count or 0) + 1
    else
      merged[#merged + 1] = u
    end
  end

  return merged
end

---Split a single oversized non-space token so every piece fits `max_width` (at least 1 grapheme).
---@param text string
---@param font renderer.font
---@param max_width number
---@return string[]
function md_layout.split_token_to_width(text, font, max_width)
  if text == "" or max_width <= 0 or font:get_width(text) <= max_width then
    return { text }
  end

  -- Step A: split at natural ASCII separators while keeping separators attached to the left chunk
  local sep_parts = {}
  local cur = {}
  local cur_len = 0
  local i = 1
  local len = #text
  while i <= len do
    local ch, cp, ni = next_utf8(text, i)
    if not ch then break end
    cur_len = cur_len + 1
    cur[cur_len] = ch
    local has_non_sep = (cur_len > 1) or (not BREAK_SEPARATORS[ch])
    if BREAK_SEPARATORS[ch] and has_non_sep and ni <= len then
      sep_parts[#sep_parts + 1] = table.concat(cur)
      cur = {}
      cur_len = 0
    end
    i = ni
  end
  if cur_len > 0 then
    sep_parts[#sep_parts + 1] = table.concat(cur)
  end

  -- Greedily pack separator parts and character-split any part still wider than max_width
  local pieces = {}
  local active = ""
  local function flush_active()
    if active ~= "" then
      pieces[#pieces + 1] = active
      active = ""
    end
  end

  local function append_part(part)
    if active ~= "" then
      local cand = active .. part
      if font:get_width(cand) <= max_width then
        active = cand
        return
      end
      flush_active()
    end

    if font:get_width(part) <= max_width then
      active = part
      return
    end

    -- Too wide on its own: greedy pack grapheme by grapheme (always >= 1 grapheme)
    for g in iter_graphemes(part) do
      if active == "" then
        active = g
      else
        local cand = active .. g
        if font:get_width(cand) <= max_width then
          active = cand
        else
          flush_active()
          active = g
        end
      end
    end
  end

  for _, part in ipairs(sep_parts) do
    append_part(part)
  end
  flush_active()

  if #pieces == 0 then
    pieces[1] = text
  end
  return pieces
end

local function make_inline_image(entry, max_height)
  if entry.status ~= "ready" or not entry.image then
    return nil
  end
  local width, height = entry.image:get_size()
  local scale = height > max_height and (max_height / height) or 1
  local scaled_width = math.max(math.floor(width * scale), 1)
  local scaled_height = math.max(math.floor(height * scale), 1)
  entry.inline_cache = entry.inline_cache or {}
  local cache_key = string.format("%dx%d", scaled_width, scaled_height)
  if entry.inline_cache[cache_key] then
    return entry.inline_cache[cache_key], scaled_width, scaled_height
  end
  local image
  if scale == 1 then
    image = entry.image
  elseif entry.type == "svg" then
    image = canvas.load_svg_image(entry.path, scaled_width, scaled_height)
  else
    image = entry.image:scaled(scaled_width, scaled_height, "nearest")
  end
  entry.inline_cache[cache_key] = image
  return image, scaled_width, scaled_height
end

local function resolve_segment_style(segment, fontset, base_color)
  local font = fontset.normal
  local color = base_color
  local background
  if segment.kind == "bold" then
    font = segment.strikethrough and (fontset.bold_strikethrough or fontset.bold) or fontset.bold
  elseif segment.kind == "italic" then
    font = segment.strikethrough and (fontset.italic_strikethrough or fontset.italic) or fontset.italic
  elseif segment.kind == "bold_italic" then
    font = segment.strikethrough and (fontset.bold_italic_strikethrough or fontset.bold_italic) or fontset.bold_italic
  elseif segment.kind == "code" then
    font = segment.strikethrough and (fontset.code_strikethrough or fontset.code) or fontset.code
    background = COLOR_BACKGROUND2
  elseif segment.strikethrough then
    font = fontset.strikethrough or fontset.normal
  end
  font = font or fontset.normal
  if segment.url then
    color = COLOR_LINK
  end
  return font, color, background
end

local function tokenize_segments_for_wrap(self, segments, fontset, base_color, line_height, yield_state)
  local tokens = {}

  for _, segment in ipairs(segments or {}) do
    maybe_yield(yield_state)
    if segment.kind == "linebreak" then
      tokens[#tokens + 1] = { type = "linebreak" }
    elseif segment.kind == "image" and segment.image_url then
      local entry = self:ensure_image_entry({
        alt = segment.alt,
        url = segment.image_url,
      })
      local added = false
      if entry.status == "ready" then
        local max_h = math.max(common.round(fontset.normal:get_height() * line_height), fontset.normal:get_height())
        local img, w, h = make_inline_image(entry, max_h)
        if img then
          tokens[#tokens + 1] = {
            type = "image",
            image = img,
            width = w,
            height = h,
            image_url = segment.image_url,
            url = segment.url,
            is_space = false,
          }
          added = true
        end
      end
      if not added then
        local text = (segment.alt and segment.alt ~= "") and segment.alt or segment.image_url
        local f = fontset.italic or fontset.normal
        tokens[#tokens + 1] = {
          text = text,
          font = f,
          color = segment.url and COLOR_LINK or COLOR_DIM,
          url = segment.url,
          is_space = false,
        }
      end
    elseif segment.kind == "code" then
      if segment.text and segment.text ~= "" then
        local f, c, bg = resolve_segment_style(segment, fontset, base_color)
        tokens[#tokens + 1] = {
          text = segment.text,
          font = f,
          color = c,
          background = bg,
          url = segment.url,
          is_space = false,
        }
      end
    else
      local f, c, bg = resolve_segment_style(segment, fontset, base_color)
      local pieces = md_layout.tokenize_text_for_wrap(segment.text or "")
      for _, p in ipairs(pieces) do
        tokens[#tokens + 1] = {
          text = p.text,
          font = f,
          color = c,
          background = bg,
          url = segment.url,
          is_space = p.is_space,
        }
      end
    end
  end

  return tokens
end

local function same_fragment_style(a, b)
  return a.type ~= "image"
    and b.type ~= "image"
    and a.font == b.font
    and a.color == b.color
    and a.background == b.background
    and a.url == b.url
end

local function coalesce_fragments(fragments)
  if not fragments or #fragments <= 1 then
    return fragments or {}
  end
  local merged = {}
  for _, frag in ipairs(fragments) do
    local prev = merged[#merged]
    if prev and same_fragment_style(prev, frag) then
      prev.text = (prev.text or "") .. (frag.text or "")
      prev.width = nil
    else
      local copy = {}
      for k, v in pairs(frag) do
        copy[k] = v
      end
      merged[#merged + 1] = copy
    end
  end
  for _, frag in ipairs(merged) do
    if frag.type ~= "image" and frag.width == nil then
      frag.width = frag.font:get_width(frag.text or "")
    end
  end
  return merged
end

local function rebuild_command_links(cmd)
  local links
  local cursor_x = cmd.x
  for _, frag in ipairs(cmd.fragments or {}) do
    local w = frag.width or 0
    if frag.url then
      links = links or {}
      links[#links + 1] = {
        x = cursor_x,
        y = cmd.y,
        width = w,
        height = cmd.height,
        url = frag.url,
      }
    end
    cursor_x = cursor_x + w
  end
  cmd.links = links
end

local function coalesce_commands(commands)
  for _, cmd in ipairs(commands or {}) do
    if cmd.type == "text" and not cmd.tabbed and cmd.fragments and #cmd.fragments > 1 then
      cmd.fragments = coalesce_fragments(cmd.fragments)
      if cmd.links then
        rebuild_command_links(cmd)
      end
    end
  end
end

local function layout_wrapped_cell_lines(self, segments, fontset, base_color, max_width, line_height, yield_state)
  local raw_tokens = tokenize_segments_for_wrap(self, segments, fontset, base_color, line_height, yield_state)

  -- Split any single non-space token wider than max_width so nothing overflows a column
  local tokens = {}
  for _, tok in ipairs(raw_tokens) do
    maybe_yield(yield_state)
    if tok.type == "linebreak" then
      tokens[#tokens + 1] = tok
    elseif tok.type == "image" then
      tokens[#tokens + 1] = tok
    else
      tok.width = tok.font:get_width(tok.text)
      if not tok.is_space and max_width > 0 and tok.width > max_width then
        local pieces = md_layout.split_token_to_width(tok.text, tok.font, max_width)
        for _, piece in ipairs(pieces) do
          tokens[#tokens + 1] = {
            text = piece,
            font = tok.font,
            color = tok.color,
            background = tok.background,
            url = tok.url,
            is_space = false,
            width = tok.font:get_width(piece),
          }
        end
      else
        tokens[#tokens + 1] = tok
      end
    end
  end

  local default_h = fontset.normal:get_height()
  local lines = {}
  local cur_frags = {}
  local cur_w = 0
  local cur_font_h = default_h
  local used_width = 0

  local function push_line()
    while cur_frags[#cur_frags] and cur_frags[#cur_frags].is_space do
      table.remove(cur_frags)
    end
    cur_frags = coalesce_fragments(cur_frags)
    local w = 0
    for _, f in ipairs(cur_frags) do
      w = w + (f.width or 0)
    end
    local h = math.max(common.round(cur_font_h * line_height), cur_font_h)
    lines[#lines + 1] = {
      indent = 0,
      width = w,
      height = h,
      fragments = cur_frags,
    }
    used_width = math.max(used_width, w)
    cur_frags = {}
    cur_w = 0
    cur_font_h = default_h
  end

  for _, tok in ipairs(tokens) do
    maybe_yield(yield_state)
    if tok.type == "linebreak" then
      push_line()
    elseif tok.is_space and #cur_frags == 0 then
      -- skip leading space on wrapped line
    elseif tok.is_space and cur_w + tok.width > max_width then
      push_line()
    else
      if not tok.is_space and #cur_frags > 0 and cur_w + tok.width > max_width then
        push_line()
      end
      cur_frags[#cur_frags + 1] = tok
      cur_w = cur_w + tok.width
      local th = (tok.type == "image") and tok.height or tok.font:get_height()
      if th > cur_font_h then
        cur_font_h = th
      end
    end
  end

  if #cur_frags > 0 or #lines == 0 then
    push_line()
  end

  return lines, used_width
end

local function make_header_fontset(body_fontset)
  local bold = body_fontset.bold or body_fontset.normal
  local bi = body_fontset.bold_italic or body_fontset.italic or bold
  return {
    normal = bold,
    bold = bold,
    italic = bi,
    bold_italic = bi,
    code = body_fontset.code or body_fontset.normal,
    strikethrough = body_fontset.bold_strikethrough or body_fontset.strikethrough or bold,
    bold_strikethrough = body_fontset.bold_strikethrough or body_fontset.strikethrough or bold,
    italic_strikethrough = body_fontset.bold_italic_strikethrough or body_fontset.italic_strikethrough or bi,
    bold_italic_strikethrough = body_fontset.bold_italic_strikethrough or body_fontset.bold_strikethrough or bi,
    code_strikethrough = body_fontset.code_strikethrough or body_fontset.code or body_fontset.normal,
  }
end

local function measure_cell_metrics(self, cell, fontset, line_height, scale, cjk_w, yield_state)
  if not cell then
    return cjk_w * 2, cjk_w * 2
  end
  if cell.type == "image" then
    local entry = self:ensure_image_entry(cell)
    if entry.status == "ready" and entry.image then
      local w = entry.image:get_size()
      local min_w = math.min(w, math.max(cjk_w * 4, common.round(64 * scale)))
      return min_w, w
    end
    local label = (cell.alt and cell.alt ~= "") and cell.alt or (cell.url or "image")
    local msg = entry.status == "loading"
      and ("Loading image: " .. label)
      or ("Image unavailable: " .. label)
    local fw = fontset.normal:get_width(msg)
    return math.min(fw, math.max(cjk_w * 4, common.round(80 * scale))), fw
  end

  local tokens = tokenize_segments_for_wrap(self, cell.segments, fontset, COLOR_TEXT, line_height, yield_state)
  local max_line_w = 0
  local cur_line_w = 0
  local max_tok_w = 0
  for _, tok in ipairs(tokens) do
    maybe_yield(yield_state)
    if tok.type == "linebreak" then
      if cur_line_w > max_line_w then max_line_w = cur_line_w end
      cur_line_w = 0
    else
      local w = (tok.type == "image") and tok.width or tok.font:get_width(tok.text)
      cur_line_w = cur_line_w + w
      if not tok.is_space and w > max_tok_w then
        max_tok_w = w
      end
    end
  end
  if cur_line_w > max_line_w then
    max_line_w = cur_line_w
  end

  local pref = math.max(max_line_w, cjk_w * 2)
  local cap = math.max(cjk_w * 4, math.floor(90 * scale))
  local min_w = math.min(pref, math.max(math.min(max_tok_w, cap), cjk_w * 2))
  return min_w, pref
end

---Compute table inner column widths using iterative water-filling so compact columns keep their
---natural single-line width while wide columns share remaining space proportionally and fit `max_width`.
function md_layout.compute_table_column_widths(self, block, body_fontset, header_fontset, max_width, metrics, yield_state)
  local columns = #block.headers
  if columns == 0 then
    return {}
  end

  local scale = metrics.scale
  local cjk_w = math.max(12, body_fontset.normal:get_width("中"))
  local soft_mins = {}
  local preferreds = {}

  for col = 1, columns do
    maybe_yield(yield_state)
    local min_w, pref_w = measure_cell_metrics(self, block.headers[col], header_fontset, metrics.line_height, scale, cjk_w, yield_state)
    for _, row in ipairs(block.rows or {}) do
      maybe_yield(yield_state)
      local cm, cp = measure_cell_metrics(self, row[col], body_fontset, metrics.line_height, scale, cjk_w, yield_state)
      if cm > min_w then min_w = cm end
      if cp > pref_w then pref_w = cp end
    end
    preferreds[col] = math.max(pref_w, cjk_w * 2)
    soft_mins[col] = math.min(preferreds[col], math.max(min_w, cjk_w * 2))
  end

  local table_available = math.floor(max_width - metrics.table_border * (columns + 1) - metrics.cell_pad_x * 2 * columns)
  local min_readable_col = math.max(math.ceil(cjk_w * 3), common.round(42 * scale))
  local effective_available = math.max(table_available, columns * min_readable_col)

  local widths = {}
  local pref_ceil_total = 0
  for col = 1, columns do
    pref_ceil_total = pref_ceil_total + math.ceil(preferreds[col])
  end

  if pref_ceil_total <= effective_available then
    local pad_bonus = (pref_ceil_total + 2 * columns <= effective_available) and 2 or 0
    local used = 0
    for col = 1, columns do
      widths[col] = math.ceil(preferreds[col]) + pad_bonus
      used = used + widths[col]
    end
    local extra = effective_available - used
    if extra > 0 then
      local weight_sum = 0
      for col = 1, columns do
        weight_sum = weight_sum + preferreds[col]
      end
      weight_sum = math.max(weight_sum, 1)
      local added = 0
      for col = 1, columns do
        local add = math.floor(extra * (preferreds[col] / weight_sum))
        widths[col] = widths[col] + add
        added = added + add
      end
      local rem = extra - added
      local col = 1
      while rem > 0 do
        widths[col] = widths[col] + 1
        rem = rem - 1
        col = col % columns + 1
      end
    end
    return widths
  end

  -- Water-fill compact columns first so narrow labels/timestamps never wrap needlessly
  local locked = {}
  local remaining = effective_available
  local unlocked_count = columns

  local changed = true
  while changed and unlocked_count > 0 do
    changed = false
    local fair = remaining / unlocked_count
    for col = 1, columns do
      if not locked[col] then
        local desired = math.ceil(preferreds[col]) + 2
        if desired <= fair then
          local alloc = math.max(1, math.min(math.floor(fair), desired))
          widths[col] = alloc
          locked[col] = true
          remaining = remaining - alloc
          unlocked_count = unlocked_count - 1
          changed = true
          break
        end
      end
    end
  end

  if unlocked_count > 0 then
    local unlocked_cols = {}
    local min_floor = {}
    local min_floor_sum = 0
    for col = 1, columns do
      if not locked[col] then
        unlocked_cols[#unlocked_cols + 1] = col
        local mf = math.min(math.ceil(soft_mins[col]), math.floor(remaining / unlocked_count))
        mf = math.max(1, mf)
        min_floor[col] = mf
        min_floor_sum = min_floor_sum + mf
      end
    end

    if min_floor_sum > remaining then
      local used = 0
      for _, col in ipairs(unlocked_cols) do
        local w = math.max(1, math.floor(remaining * (min_floor[col] / min_floor_sum)))
        widths[col] = w
        used = used + w
      end
      local rem = remaining - used
      local idx = 1
      while rem > 0 do
        local col = unlocked_cols[idx]
        widths[col] = widths[col] + 1
        rem = rem - 1
        idx = idx % #unlocked_cols + 1
      end
    else
      local leftover = remaining - min_floor_sum
      local weights = {}
      local weight_sum = 0
      for _, col in ipairs(unlocked_cols) do
        local w = math.sqrt(math.max(preferreds[col] - min_floor[col], 1))
        weights[col] = w
        weight_sum = weight_sum + w
      end
      weight_sum = math.max(weight_sum, 1)

      local used = 0
      for _, col in ipairs(unlocked_cols) do
        local alloc = min_floor[col] + math.floor(leftover * (weights[col] / weight_sum))
        widths[col] = alloc
        used = used + alloc
      end
      local rem = remaining - used
      local idx = 1
      while rem > 0 do
        local col = unlocked_cols[idx]
        widths[col] = widths[col] + 1
        rem = rem - 1
        idx = idx % #unlocked_cols + 1
      end
    end
  end

  return widths
end

local function emit_table_text_line(commands, x, y, line, clip)
  local links
  local offset_x = 0
  for _, frag in ipairs(line.fragments) do
    if frag.url then
      links = links or {}
      links[#links + 1] = {
        x = x + offset_x,
        y = y,
        width = frag.width or 0,
        height = line.height,
        url = frag.url,
      }
    end
    offset_x = offset_x + (frag.width or 0)
  end
  commands[#commands + 1] = {
    type = "text",
    x = x,
    y = y,
    height = line.height,
    links = links,
    fragments = line.fragments,
    clip = clip,
  }
end

local function render_table_block(self, commands, y, block, body_fontset, max_width, x_offset, metrics, yield_state)
  x_offset = x_offset or 0
  local header_fontset = make_header_fontset(body_fontset)
  local column_widths = md_layout.compute_table_column_widths(
    self, block, body_fontset, header_fontset, max_width, metrics, yield_state
  )

  local column_offsets = {}
  local total_width = metrics.table_border
  for col = 1, #column_widths do
    column_offsets[col] = total_width
    total_width = total_width + column_widths[col] + metrics.cell_pad_x * 2 + metrics.table_border
  end

  local rows = {
    { header = true, cells = block.headers },
  }
  for _, row in ipairs(block.rows or {}) do
    rows[#rows + 1] = { header = false, cells = row }
  end

  local laid_out_rows = {}
  local table_height = metrics.table_border

  for row_index, row in ipairs(rows) do
    maybe_yield(yield_state)
    local row_height = 0
    local cell_layouts = {}
    local fontset = row.header and header_fontset or body_fontset

    for col = 1, #column_widths do
      maybe_yield(yield_state)
      local cell = row.cells[col]
      local col_w = math.max(column_widths[col], 1)

      if cell and cell.type == "image" then
        local entry = self:ensure_image_entry(cell)
        if entry.status == "ready" then
          local image, image_w, image_h = self:get_scaled_image(entry, col_w)
          if image then
            row_height = math.max(row_height, image_h)
            cell_layouts[col] = {
              type = "image",
              image = image,
              width = image_w,
              height = image_h,
              url = cell.url,
              link_url = cell.link_url,
            }
          end
        end
        if not cell_layouts[col] then
          local label = (cell.alt and cell.alt ~= "") and cell.alt or (cell.url or "image")
          local msg = entry.status == "loading"
            and ("Loading image: " .. label)
            or ("Image unavailable: " .. label)
          local lines = layout_wrapped_cell_lines(
            self, { { kind = "italic", text = msg } }, fontset, COLOR_DIM, col_w, metrics.line_height, yield_state
          )
          local ch = 0
          for _, ln in ipairs(lines) do ch = ch + ln.height end
          row_height = math.max(row_height, ch)
          cell_layouts[col] = { type = "text", lines = lines }
        end
      else
        local segments = (cell and cell.segments) or { { kind = "text", text = "" } }
        local lines = layout_wrapped_cell_lines(
          self, segments, fontset, COLOR_TEXT, col_w, metrics.line_height, yield_state
        )
        local ch = 0
        for _, ln in ipairs(lines) do ch = ch + ln.height end
        row_height = math.max(row_height, ch)
        cell_layouts[col] = { type = "text", lines = lines }
      end
    end

    row_height = row_height + metrics.cell_pad_y * 2
    laid_out_rows[row_index] = {
      header = row.header,
      height = row_height,
      cells = cell_layouts,
    }
    table_height = table_height + row_height + metrics.table_border
  end

  local current_y = y + metrics.table_border
  for _, row in ipairs(laid_out_rows) do
    maybe_yield(yield_state)
    if row.header then
      commands[#commands + 1] = {
        type = "rect",
        x = x_offset + metrics.table_border,
        y = current_y,
        width = math.max(1, total_width - metrics.table_border * 2),
        height = row.height,
        color = COLOR_BACKGROUND2,
      }
    end

    for col = 1, #column_widths do
      local cell = row.cells[col]
      local inner_width = column_widths[col]
      local alignment = (block.alignments and block.alignments[col]) or "left"
      local cell_clip = {
        x = x_offset + column_offsets[col] + 1,
        y = current_y,
        width = math.max(1, inner_width + metrics.cell_pad_x * 2 - 2),
        height = row.height,
      }

      if cell.type == "image" then
        local image_x = x_offset + column_offsets[col] + metrics.cell_pad_x
        if alignment == "center" then
          image_x = image_x + math.max(math.floor((inner_width - cell.width) / 2), 0)
        elseif alignment == "right" then
          image_x = image_x + math.max(inner_width - cell.width, 0)
        end
        commands[#commands + 1] = {
          type = "image",
          x = image_x,
          y = current_y + metrics.cell_pad_y + math.max(math.floor((row.height - metrics.cell_pad_y * 2 - cell.height) / 2), 0),
          width = cell.width,
          height = cell.height,
          image = cell.image,
          image_url = cell.url,
          link_url = cell.link_url,
          clip = cell_clip,
        }
      else
        local content_y = current_y + metrics.cell_pad_y
        for _, line in ipairs(cell.lines) do
          local line_x = x_offset + column_offsets[col] + metrics.cell_pad_x
          if alignment == "center" then
            line_x = line_x + math.max(math.floor((inner_width - line.width) / 2), 0)
          elseif alignment == "right" then
            line_x = line_x + math.max(inner_width - line.width, 0)
          end
          emit_table_text_line(commands, line_x, content_y, line, cell_clip)
          content_y = content_y + line.height
        end
      end
    end

    current_y = current_y + row.height + metrics.table_border
  end

  -- Horizontal rules
  local line_y = y
  commands[#commands + 1] = {
    type = "rect",
    x = x_offset,
    y = line_y,
    width = total_width,
    height = metrics.table_border,
    color = COLOR_DIVIDER,
  }
  for _, row in ipairs(laid_out_rows) do
    line_y = line_y + row.height + metrics.table_border
    commands[#commands + 1] = {
      type = "rect",
      x = x_offset,
      y = line_y,
      width = total_width,
      height = metrics.table_border,
      color = COLOR_DIVIDER,
    }
  end

  -- Vertical rules
  local line_x = 0
  for col_i = 0, #column_widths do
    commands[#commands + 1] = {
      type = "rect",
      x = x_offset + line_x,
      y = y,
      width = metrics.table_border,
      height = table_height,
      color = COLOR_DIVIDER,
    }
    if column_offsets[col_i + 1] then
      line_x = column_offsets[col_i + 1] + column_widths[col_i + 1] + metrics.cell_pad_x * 2
    end
  end

  return y + table_height + metrics.block_spacing, total_width
end

local function prepare_segments(segments, fontset, max_width)
  if type(segments) ~= "table" then
    return segments
  end
  local out = {}
  for _, seg in ipairs(segments) do
    if seg.kind == "linebreak" or seg.kind == "image" then
      out[#out + 1] = seg
    elseif seg.kind == "code" then
      local txt = seg.text or ""
      if txt ~= "" then
        local f = resolve_segment_style(seg, fontset, COLOR_TEXT)
        if max_width > 0 and f:get_width(txt) > max_width then
          for _, piece in ipairs(md_layout.split_token_to_width(txt, f, max_width)) do
            local clone = {}
            for k, v in pairs(seg) do clone[k] = v end
            clone.text = piece
            out[#out + 1] = clone
          end
        else
          out[#out + 1] = seg
        end
      end
    else
      local f = resolve_segment_style(seg, fontset, COLOR_TEXT)
      local pieces = md_layout.tokenize_text_for_wrap(seg.text or "")
      for _, p in ipairs(pieces) do
        if not p.is_space and max_width > 0 and f:get_width(p.text) > max_width then
          for _, sp in ipairs(md_layout.split_token_to_width(p.text, f, max_width)) do
            local clone = {}
            for k, v in pairs(seg) do clone[k] = v end
            clone.text = sp
            out[#out + 1] = clone
          end
        else
          local clone = {}
          for k, v in pairs(seg) do clone[k] = v end
          clone.text = p.text
          out[#out + 1] = clone
        end
      end
    end
  end
  return out
end

local function prepare_blocks_for_wrap(blocks, fonts, avail_width, metrics)
  local out = {}
  for i, block in ipairs(blocks or {}) do
    local clone = {}
    for k, v in pairs(block) do clone[k] = v end

    if block.type == "heading" then
      local fs = (fonts.heading and fonts.heading[block.level]) or fonts.body
      clone.segments = prepare_segments(block.segments, fs, avail_width)
    elseif block.type == "paragraph" then
      clone.segments = prepare_segments(block.segments, fonts.body, avail_width)
    elseif block.type == "quote" then
      local nested_w = math.max(avail_width - metrics.quote_offset, 1)
      clone.blocks = prepare_blocks_for_wrap(block.blocks or {}, fonts, nested_w, metrics)
    elseif block.type == "table" then
      local hdr_fs = make_header_fontset(fonts.body)
      local nh = {}
      for ci, c in ipairs(block.headers or {}) do
        if type(c) == "table" and c.type == "text" then
          local cc = {}
          for k, v in pairs(c) do cc[k] = v end
          cc.segments = prepare_segments(c.segments, hdr_fs, avail_width)
          nh[ci] = cc
        else
          nh[ci] = c
        end
      end
      clone.headers = nh
      local nr = {}
      for ri, row in ipairs(block.rows or {}) do
        local nrow = {}
        for ci, c in ipairs(row) do
          if type(c) == "table" and c.type == "text" then
            local cc = {}
            for k, v in pairs(c) do cc[k] = v end
            cc.segments = prepare_segments(c.segments, fonts.body, avail_width)
            nrow[ci] = cc
          else
            nrow[ci] = c
          end
        end
        nr[ri] = nrow
      end
      clone.rows = nr
    elseif block.type == "definition_list" then
      local nitems = {}
      for ii, item in ipairs(block.items or {}) do
        local nitem = {}
        for k, v in pairs(item) do nitem[k] = v end
        nitem.term_segments = prepare_segments(item.term_segments, make_header_fontset(fonts.body), avail_width)
        local ndefs = {}
        for di, def in ipairs(item.definitions or {}) do
          local ndef = {}
          for k, v in pairs(def) do ndef[k] = v end
          ndef.blocks = prepare_blocks_for_wrap(def.blocks or {}, fonts, math.max(avail_width - metrics.list_indent, 1), metrics)
          ndefs[di] = ndef
        end
        nitem.definitions = ndefs
        nitems[ii] = nitem
      end
      clone.items = nitems
    elseif block.items then
      local nitems = {}
      for ii, item in ipairs(block.items) do
        local nitem = {}
        for k, v in pairs(item) do nitem[k] = v end
        local indent = metrics.list_indent * ((item.nesting or 0) + 1) + metrics.cell_pad_x
        local nested_w = math.max(avail_width - indent, 1)
        if item.blocks then
          nitem.blocks = prepare_blocks_for_wrap(item.blocks, fonts, nested_w, metrics)
        elseif item.segments then
          nitem.segments = prepare_segments(item.segments, fonts.body, nested_w)
        end
        nitems[ii] = nitem
      end
      clone.items = nitems
    end

    out[i] = clone
  end
  return out
end

local function translate_command_y(cmd, dy)
  local copy = {}
  for k, v in pairs(cmd) do copy[k] = v end
  if type(copy.y) == "number" then
    copy.y = copy.y + dy
  end
  if copy.links then
    local nlinks = {}
    for i, link in ipairs(copy.links) do
      local nl = {}
      for k, v in pairs(link) do nl[k] = v end
      if type(nl.y) == "number" then
        nl.y = nl.y + dy
      end
      nlinks[i] = nl
    end
    copy.links = nlinks
  end
  if copy.clip then
    copy.clip = {
      x = copy.clip.x,
      y = (copy.clip.y or 0) + dy,
      width = copy.clip.width,
      height = copy.clip.height,
    }
  end
  return copy
end

local function restore_preserved_scroll_mv(self)
  local preserved = self.preserved_scroll
  if not preserved then
    return false
  end
  local should_restore = (self.scroll.to.y or 0) == preserved.to_y
  self.preserved_scroll = nil
  if should_restore then
    self.scroll.y = preserved.y
    self.scroll.to.y = preserved.to_y
  end
  return should_restore
end

local function notify_ready_mv(self)
  if self.parsing or self.layouting then
    return
  end
  local callbacks = self._ready_callbacks
  if not callbacks or #callbacks == 0 then
    return
  end
  self._ready_callbacks = nil
  for _, cb in ipairs(callbacks) do
    cb(self)
  end
end

local function should_draw_command(cmd, phase)
  if phase == "background" then
    return cmd.type == "rect" or cmd.type == "text"
  elseif phase == "foreground" then
    return cmd.type ~= "rect"
  end
  return true
end

local function draw_layout_commands_clipped(commands, start_x, start_y, clip_x, clip_y, clip_w, clip_h, phase, metrics)
  core.push_clip_rect(clip_x, clip_y, clip_w, clip_h)

  for _, command in ipairs(commands or {}) do
    local x = start_x + command.x
    local y = start_y + command.y
    if should_draw_command(command, phase) and y + command.height >= clip_y and y <= clip_y + clip_h then
      local pushed_cell_clip = false
      if command.clip then
        core.push_clip_rect(
          start_x + command.clip.x,
          start_y + command.clip.y,
          command.clip.width,
          command.clip.height
        )
        pushed_cell_clip = true
      end

      if command.type == "rect" then
        renderer.draw_rect(x, y, command.width, command.height, resolve_color(command.color))
      elseif command.type == "checkbox" then
        common.draw_text(command.font, resolve_color(command.color), command.checked and "☑" or "☐",
          "left", x, y, command.width, command.height)
      elseif command.type == "image" then
        renderer.draw_canvas(command.image, x, y)
      elseif command.type == "text" then
        local cursor_x = x
        local tab_offset = 0
        for _, fragment in ipairs(command.fragments or {}) do
          if fragment.type == "image" then
            if phase ~= "background" then
              local draw_y = y + math.max(math.floor((command.height - fragment.height) / 2), 0)
              renderer.draw_canvas(fragment.image, cursor_x, draw_y)
            end
            cursor_x = cursor_x + fragment.width
          else
            local font_height = fragment.font:get_height()
            local draw_y = y + (command.height - font_height) / 2
            if fragment.background and phase ~= "foreground" then
              renderer.draw_rect(
                cursor_x,
                draw_y - metrics.inline_code_pad_y,
                fragment.width,
                font_height + metrics.inline_code_pad_y * 2,
                resolve_color(fragment.background)
              )
            end
            if phase ~= "background" then
              cursor_x = renderer.draw_text(
                fragment.font,
                fragment.text,
                cursor_x,
                draw_y,
                resolve_color(fragment.color),
                command.tabbed and { tab_offset = tab_offset } or nil
              )
            else
              cursor_x = cursor_x + fragment.width
            end
          end
          if command.tabbed then
            tab_offset = cursor_x - x
          end
        end
      end

      if pushed_cell_clip then
        core.pop_clip_rect()
      end
    end
  end

  core.pop_clip_rect()
end

local function command_text(command)
  local parts = {}
  for _, frag in ipairs(command.fragments or {}) do
    if frag.text and frag.text ~= "" then
      parts[#parts + 1] = frag.text
    end
  end
  return table.concat(parts)
end

local function collect_selectable_lines_mv(self)
  local lines = {}
  local text = {}
  local position = 1

  local function append_commands(commands)
    for _, cmd in ipairs(commands or {}) do
      if cmd.type == "text" then
        local line_text = command_text(cmd)
        if line_text ~= "" then
          if #text > 0 then
            text[#text + 1] = "\n"
            position = position + 1
          end
          lines[#lines + 1] = {
            command = cmd,
            text = line_text,
            start = position,
            stop = position + #line_text,
          }
          text[#text + 1] = line_text
          position = position + #line_text
        end
      end
    end
  end

  append_commands(self:ensure_layout().commands)
  local partial_layout = self:ensure_partial_layout()
  if partial_layout then
    append_commands(partial_layout.commands)
  end

  return lines, table.concat(text)
end

local function measure_fragment_prefix(command, fragment, text, width)
  if command.tabbed then
    return fragment.font:get_width(text, { tab_offset = width })
  end
  return fragment.font:get_width(text)
end

local function text_offset_x(command, offset)
  local width = 0
  local remaining = offset
  for _, fragment in ipairs(command.fragments or {}) do
    local text = fragment.text or ""
    if text ~= "" then
      if remaining <= 0 then
        break
      elseif remaining >= #text then
        width = width + fragment.width
        remaining = remaining - #text
      else
        local prefix = text:sub(1, remaining)
        while remaining > 0 and common.is_utf8_cont(text, remaining + 1) do
          remaining = remaining - 1
          prefix = text:sub(1, remaining)
        end
        width = width + measure_fragment_prefix(command, fragment, prefix, width)
        break
      end
    end
  end
  return width
end

local function sorted_selection_mv(self)
  local a, c = self.selection_anchor, self.selection_cursor
  if not a or not c or a == c then
    return nil
  end
  return math.min(a, c), math.max(a, c)
end

local function draw_selection_clipped(self, start_x, start_y, clip_x, clip_y, clip_w, clip_h)
  local sel_start, sel_stop = sorted_selection_mv(self)
  if not sel_start then
    return
  end

  core.push_clip_rect(clip_x, clip_y, clip_w, clip_h)
  for _, line in ipairs(collect_selectable_lines_mv(self)) do
    local from = math.max(sel_start, line.start)
    local to = math.min(sel_stop, line.stop)
    if from < to then
      local cmd = line.command
      local ry = start_y + cmd.y
      if ry + cmd.height >= clip_y and ry <= clip_y + clip_h then
        local pushed_cell_clip = false
        if cmd.clip then
          core.push_clip_rect(
            start_x + cmd.clip.x,
            start_y + cmd.clip.y,
            cmd.clip.width,
            cmd.clip.height
          )
          pushed_cell_clip = true
        end
        local x1 = start_x + cmd.x + text_offset_x(cmd, from - line.start)
        local x2 = start_x + cmd.x + text_offset_x(cmd, to - line.start)
        renderer.draw_rect(x1, ry, math.max(x2 - x1, 1), cmd.height, style.selection)
        if pushed_cell_clip then
          core.pop_clip_rect()
        end
      end
    end
  end
  core.pop_clip_rect()
end

local function nearest_text_position(command, line, content_x)
  local relative_x = content_x - command.x
  if relative_x <= 0 then
    return line.start
  end
  local position = line.start
  local cursor_x = 0
  for _, fragment in ipairs(command.fragments or {}) do
    local text = fragment.text or ""
    for char in common.utf8_chars(text) do
      local next_x = cursor_x + measure_fragment_prefix(command, fragment, char, cursor_x)
      if relative_x < cursor_x + (next_x - cursor_x) / 2 then
        return position
      end
      cursor_x = next_x
      position = position + #char
    end
  end
  return line.stop
end

local function command_total_width(command)
  local w = 0
  for _, frag in ipairs(command.fragments or {}) do
    w = w + (frag.width or 0)
  end
  return w
end

---Attach table-wrapping, water-filling column sizing, per-cell clipping,
---and multi-column selection hit-testing to a DocLens-owned MarkdownView instance.
---@param mv core.markdownview
function md_layout.attach(mv)
  if not mv or mv._doclens_layout_attached then
    return
  end
  mv._doclens_layout_attached = true

  local orig_ensure_layout = mv.ensure_layout

  local function empty_layout(width)
    return {
      width = width,
      height = 0,
      content_width = 0,
      commands = {},
      anchors = {},
    }
  end

  local function run_non_table_chunk(self, chunk, fonts, width, metrics)
    if #chunk == 0 then
      return nil
    end
    local saved_blocks = self.blocks
    local saved_layout = self.layout
    local saved_partial_layout = self.partial_layout
    local saved_pending_layout = self.pending_layout
    local saved_stale_layout = self.stale_layout
    local saved_preserved = self.preserved_scroll
    local saved_pend_scroll = self.pending_scrollable_size
    local saved_pend_hscroll = self.pending_h_scrollable_size
    local saved_callbacks = self._ready_callbacks
    local saved_layouting = self.layouting
    local saved_threshold = self.async_layout_threshold
    local saved_size_x = self.size.x

    local min_wrap_w = math.ceil(40 * metrics.scale)
    self.blocks = (width >= min_wrap_w) and prepare_blocks_for_wrap(chunk, fonts, width, metrics) or chunk
    self.layout = nil
    self.partial_layout = nil
    self.pending_layout = nil
    self.stale_layout = nil
    self.preserved_scroll = nil
    self.pending_scrollable_size = nil
    self.pending_h_scrollable_size = nil
    self._ready_callbacks = nil
    self.layouting = false
    self.async_layout_threshold = -1
    self.size.x = width + (style.padding and style.padding.x or metrics.cell_pad_x) * 2

    local ok, slice_layout = pcall(orig_ensure_layout, self)

    self.blocks = saved_blocks
    self.layout = saved_layout
    self.partial_layout = saved_partial_layout
    self.pending_layout = saved_pending_layout
    self.stale_layout = saved_stale_layout
    self.preserved_scroll = saved_preserved
    self.pending_scrollable_size = saved_pend_scroll
    self.pending_h_scrollable_size = saved_pend_hscroll
    self._ready_callbacks = saved_callbacks
    self.layouting = saved_layouting
    self.async_layout_threshold = saved_threshold
    self.size.x = saved_size_x

    if not ok then
      error(slice_layout, 2)
    end
    coalesce_commands(slice_layout and slice_layout.commands)
    return slice_layout
  end

  local function build_hybrid_layout(self, blocks, fonts, width, metrics, yield_state)
    local commands = {}
    local anchors = {}
    local y = 0
    local content_width = 0
    local chunk = {}

    local function flush_chunk()
      if #chunk == 0 then
        return
      end
      local slice_layout = run_non_table_chunk(self, chunk, fonts, width, metrics)
      chunk = {}
      if slice_layout then
        for _, cmd in ipairs(slice_layout.commands or {}) do
          commands[#commands + 1] = translate_command_y(cmd, y)
        end
        for name, ay in pairs(slice_layout.anchors or {}) do
          anchors[name] = ay + y
        end
        content_width = math.max(content_width, slice_layout.content_width or 0)
        if (slice_layout.height or 0) > 0 or #(slice_layout.commands or {}) > 0 then
          y = y + (slice_layout.height or 0) + metrics.block_spacing
        end
      end
      maybe_yield(yield_state)
    end

    for _, block in ipairs(blocks or {}) do
      if block.type == "table" then
        flush_chunk()
        local next_y, table_w = render_table_block(
          self, commands, y, block, fonts.body, width, 0, metrics, yield_state
        )
        y = next_y
        content_width = math.max(content_width, table_w or 0)
        maybe_yield(yield_state)
      else
        chunk[#chunk + 1] = block
      end
    end
    flush_chunk()

    return {
      width = width,
      height = y > 0 and math.max(0, y - metrics.block_spacing) or 0,
      content_width = content_width,
      commands = commands,
      anchors = anchors,
    }
  end

  function mv:ensure_layout()
    local metrics = get_metrics()
    local pad_x = style.padding and style.padding.x or metrics.cell_pad_x
    local width = math.max((self.size and self.size.x or 0) - pad_x * 2, 1)

    if self.parsing then
      return self.stale_layout or self.layout or empty_layout(width)
    end

    if self.stale_layout
      and (
        self.partial_commit_stale_frame == core.frame_start
        or self.append_stale_frame == core.frame_start
      )
    then
      core.redraw = true
      return self.stale_layout
    end

    if self.virtualized then
      return orig_ensure_layout(self)
    end

    if self.layout and self.layout.width == width then
      return self.layout
    end

    if self.layouting and self.pending_layout and self.pending_layout.width == width then
      return self.layout or self.pending_layout.previous or self.stale_layout or empty_layout(width)
    end

    local fonts = self:get_font_cache()
    local threshold = self.async_layout_threshold
    if threshold == nil then
      threshold = MarkdownView.async_layout_threshold
    end
    threshold = threshold or ASYNC_LAYOUT_THRESHOLD
    local text_len = self._text_length or #(rawget(self, "text") or "")

    if threshold >= 0 and text_len > threshold then
      self.layouting = true
      self._layout_generation = (self._layout_generation or 0) + 1
      local generation = self._layout_generation
      local blocks = self.blocks
      local references = self.references
      local footnotes = self.footnotes
      local previous = self.layout or self.stale_layout
      self.pending_layout = {
        width = width,
        previous = previous,
      }
      core.add_background_thread(function()
        local yield_state = {
          yieldable = can_yield_layout(),
          next_yield_time = system.get_time() + PARSE_YIELD_INTERVAL,
        }
        local built = build_hybrid_layout(self, blocks, fonts, width, metrics, yield_state)
        if self._layout_generation ~= generation
          or self.blocks ~= blocks
          or self.references ~= references
          or self.footnotes ~= footnotes
        then
          return
        end
        self.layout = built
        restore_preserved_scroll_mv(self)
        self.partial_layout = nil
        self.pending_layout = nil
        self.pending_scrollable_size = nil
        self.pending_h_scrollable_size = nil
        self.stale_layout = nil
        self.partial_commit_stale_frame = nil
        self.append_stale_frame = nil
        self.layouting = false
        notify_ready_mv(self)
        core.redraw = true
      end, self._layout_thread_key)
      core.redraw = true
      return previous or empty_layout(width)
    end

    self.layout = build_hybrid_layout(self, self.blocks, fonts, width, metrics, nil)
    restore_preserved_scroll_mv(self)
    self.partial_layout = nil
    self.pending_scrollable_size = nil
    self.pending_h_scrollable_size = nil
    self.stale_layout = nil
    self.partial_commit_stale_frame = nil
    self.append_stale_frame = nil
    self.layouting = false
    notify_ready_mv(self)
    return self.layout
  end

  function mv:draw()
    self:draw_background(style.background)

    local metrics = get_metrics()
    local pad_x = style.padding and style.padding.x or metrics.cell_pad_x
    local pad_y = style.padding and style.padding.y or metrics.block_spacing
    local layout = self:ensure_layout()
    local ox, oy = self:get_content_offset()
    local clip_x, clip_y = self.position.x, self.position.y
    local clip_w, clip_h = self.size.x, self.size.y
    local start_x = ox + pad_x
    local start_y = oy + pad_y

    draw_layout_commands_clipped(layout.commands, start_x, start_y, clip_x, clip_y, clip_w, clip_h, "background", metrics)
    local partial_layout = self:ensure_partial_layout()
    if partial_layout then
      draw_layout_commands_clipped(partial_layout.commands, start_x, start_y, clip_x, clip_y, clip_w, clip_h, "background", metrics)
    end
    draw_selection_clipped(self, start_x, start_y, clip_x, clip_y, clip_w, clip_h)
    draw_layout_commands_clipped(layout.commands, start_x, start_y, clip_x, clip_y, clip_w, clip_h, "foreground", metrics)
    if partial_layout then
      draw_layout_commands_clipped(partial_layout.commands, start_x, start_y, clip_x, clip_y, clip_w, clip_h, "foreground", metrics)
    end
    self:draw_scrollbar()
  end

  function mv:get_text_position_at(x, y)
    local lines = collect_selectable_lines_mv(self)
    if #lines == 0 then
      return 1
    end

    local metrics = get_metrics()
    local pad_x = style.padding and style.padding.x or metrics.cell_pad_x
    local pad_y = style.padding and style.padding.y or metrics.block_spacing
    local ox, oy = self:get_content_offset()
    local content_x = x - ox - pad_x
    local content_y = y - oy - pad_y

    local y_band = {}
    local cell_band = {}
    local best_line = lines[1]
    local best_dy = math.huge
    local best_dx = math.huge

    for _, line in ipairs(lines) do
      local cmd = line.command
      local left = cmd.clip and cmd.clip.x or cmd.x
      local right = cmd.clip and (cmd.clip.x + cmd.clip.width) or (cmd.x + command_total_width(cmd))

      local dy = 0
      if content_y < cmd.y then
        dy = cmd.y - content_y
      elseif content_y >= cmd.y + cmd.height then
        dy = content_y - (cmd.y + cmd.height)
      end

      local dx = 0
      if content_x < left then
        dx = left - content_x
      elseif content_x > right then
        dx = content_x - right
      end

      if dy == 0 then
        if dx == 0 then
          return nearest_text_position(cmd, line, content_x)
        end
        y_band[#y_band + 1] = { line = line, dx = dx }
      end

      if cmd.clip
        and content_x >= cmd.clip.x and content_x < cmd.clip.x + cmd.clip.width
        and content_y >= cmd.clip.y and content_y < cmd.clip.y + cmd.clip.height
      then
        cell_band[#cell_band + 1] = { line = line, dy = dy }
      end

      if dy < best_dy or (dy == best_dy and dx < best_dx) then
        best_line = line
        best_dy = dy
        best_dx = dx
      end
    end

    if #cell_band > 0 then
      local closest_cell = cell_band[1]
      for i = 2, #cell_band do
        if cell_band[i].dy < closest_cell.dy then
          closest_cell = cell_band[i]
        end
      end
      return nearest_text_position(closest_cell.line.command, closest_cell.line, content_x)
    end

    if #y_band > 0 then
      local closest_row = y_band[1]
      for i = 2, #y_band do
        if y_band[i].dx < closest_row.dx then
          closest_row = y_band[i]
        end
      end
      return nearest_text_position(closest_row.line.command, closest_row.line, content_x)
    end

    if content_y < best_line.command.y then
      return best_line.start
    end
    return best_line.stop
  end
end

return md_layout
