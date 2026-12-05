-- mod-version:3
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local keymap = require "core.keymap"
local style = require "core.style"
local View = require "core.view"
local MarkdownView = require "core.markdownview"

local docx_parser = require "plugins.doclens.docx_parser"
local pptx_parser = require "plugins.doclens.pptx_parser"
local exact_backend = require "plugins.doclens.exact_backend"
local md_layout = require "plugins.doclens.md_layout"
local ExactText = require "plugins.doclens.exact_text_view"
local fullscreen = require "plugins.doclens.fullscreen"

---@class plugins.doclens.view : core.view
local DocLensView = View:extend()

DocLensView.context = "session"

local view_seq = 0

local active_views = {}
local global_lru_clock = 0
local global_evicted_since_gc = 0
local global_canvas_evictions = 0
local global_budget_override_bytes = nil

local view_epoch = 0
local function is_word_tab(view)
  return exact_backend.word_runtime_supports(view.path, view:get_config().exact_backend or "auto")
end

local function arm_worker_release()
  if #active_views ~= 0 then return end
  local epoch = view_epoch
  core.add_thread(function()
    coroutine.yield(4)
    while epoch == view_epoch and #active_views == 0 do
      if exact_backend.retire_idle_workers() then return end
      coroutine.yield(.10)
    end
  end)
end

local function register_active_view(view)
  for _, v in ipairs(active_views) do
    if v == view then return end
  end
  active_views[#active_views + 1] = view
  view_epoch = view_epoch + 1
end

local function unregister_active_view(view)
  for i = #active_views, 1, -1 do
    if active_views[i] == view then
      table.remove(active_views, i)
    end
  end
end

local function release_page_canvases(p)
  p.scaled_image = nil
  p.scaled_src = nil
  p.scaled_w = 0
  p.scaled_h = 0
  p.hd_image = nil
  p.hd_w = 0
  p.hd_h = 0
  p.image = nil
  p.img_w = 0
  p.img_h = 0
end

local SUPPORTED_WORD_OOXML = {
  docx = true,
  docm = true,
  dotx = true,
  dotm = true,
}

local SUPPORTED_WORD_CONVERT = {
  doc = true,
  dot = true,
  rtf = true,
  odt = true,
  wps = true,
  wpt = true,
}

local SUPPORTED_PRES_OOXML = {
  pptx = true,
  ppsx = true,
}

local SUPPORTED_PRES_CONVERT = {
  ppt = true,
  pps = true,
  odp = true,
}

local SUPPORTED_PDF = {
  pdf = true,
}

local function safe_lower(s)
  if type(s) ~= "string" then return "" end
  local ok, res = pcall(string.ulower, s)
  if ok and type(res) == "string" then
    return res
  end
  return s:lower()
end

local exact_zh = {
  ["Exact Layout text layer is disabled in DocLens settings."] = "准确格式文字层已在 DocLens 设置中关闭。",
  ["Pan"] = "拖动", ["Select Text"] = "选字", ["Fullscreen"] = "全屏", ["Exit Fullscreen"] = "退出全屏",
  ["Exporting full document…"] = "完整文档导出中…",
  ["Find in document"] = "在文档中查找", ["PDF text unavailable — install PDFium or pdftotext"] = "无 PDF 文本提取器，请安装 PDFium 或 pdftotext",
}
local function tr(s)
  local locale = package.loaded["plugins.locale_zh_cn"]
  if locale and locale.enabled and type(locale.tr) == "function" then
    return exact_zh[s] or locale.tr(s)
  end
  return s
end

function DocLensView:__tostring()
  return "DocLensView"
end

---Classify a file path into its DocLens document family.
---@param path string
---@return '"pdf"'|'"word_ooxml"'|'"word_convert"'|'"pres_ooxml"'|'"pres_convert"'|nil kind
---@return string? ext
function DocLensView.get_kind(path)
  if type(path) ~= "string" then return nil end
  local ext = path:match("%.([^.]+)$")
  if not ext then return nil end
  ext = ext:lower()
  if SUPPORTED_WORD_OOXML[ext] then return "word_ooxml", ext end
  if SUPPORTED_WORD_CONVERT[ext] then return "word_convert", ext end
  if SUPPORTED_PRES_OOXML[ext] then return "pres_ooxml", ext end
  if SUPPORTED_PRES_CONVERT[ext] then return "pres_convert", ext end
  if SUPPORTED_PDF[ext] then return "pdf", ext end
  return nil
end

---Check whether a file path can be opened in DocLens.
---@param path string
---@param include_pdf? boolean
---@param include_pres? boolean
---@return boolean supported
---@return string? ext
function DocLensView.is_supported(path, include_pdf, include_pres)
  local kind, ext = DocLensView.get_kind(path)
  if not kind then return false end
  if kind == "pdf" then
    return include_pdf ~= false, ext
  elseif kind == "pres_ooxml" or kind == "pres_convert" then
    return include_pres ~= false, ext
  end
  return true, ext
end

local function file_signature(path)
  return exact_backend.file_fingerprint(path)
end

local function draw_rounded_pill(x, y, w, h, r, fill, border)
  if w <= 0 or h <= 0 then return end
  r = math.min(common.round(r or 0), math.floor(w / 2), math.floor(h / 2))
  if border and w > 2 and h > 2 then
    if r <= 0 then
      renderer.draw_rect(x, y, w, h, border)
      renderer.draw_rect(x + 1, y + 1, w - 2, h - 2, fill)
    else
      renderer.draw_poly({
        { x + r, y }, { x + w - r, y },
        { x + w - r, y, x + w, y, x + w, y + r },
        { x + w, y + h - r },
        { x + w, y + h - r, x + w, y + h, x + w - r, y + h },
        { x + r, y + h },
        { x + r, y + h, x, y + h, x, y + h - r },
        { x, y + r },
        { x, y + r, x, y, x + r, y },
      }, border)
      local r2 = math.max(0, r - 1)
      renderer.draw_poly({
        { x + 1 + r2, y + 1 }, { x + w - 1 - r2, y + 1 },
        { x + w - 1 - r2, y + 1, x + w - 1, y + 1, x + w - 1, y + 1 + r2 },
        { x + w - 1, y + h - 1 - r2 },
        { x + w - 1, y + h - 1 - r2, x + w - 1, y + h - 1, x + w - 1 - r2, y + h - 1 },
        { x + 1 + r2, y + h - 1 },
        { x + 1 + r2, y + h - 1, x + 1, y + h - 1, x + 1, y + h - 1 - r2 },
        { x + 1, y + 1 + r2 },
        { x + 1, y + 1 + r2, x + 1, y + 1, x + 1 + r2, y + 1 },
      }, fill)
    end
  else
    if r <= 0 then
      renderer.draw_rect(x, y, w, h, fill)
    else
      renderer.draw_poly({
        { x + r, y }, { x + w - r, y },
        { x + w - r, y, x + w, y, x + w, y + r },
        { x + w, y + h - r },
        { x + w, y + h - r, x + w, y + h, x + w - r, y + h },
        { x + r, y + h },
        { x + r, y + h, x, y + h, x, y + h - r },
        { x, y + r },
        { x, y + r, x, y, x + r, y },
      }, fill)
    end
  end
end

---@param path string
---@param opts? { mode?: '"reading"'|'"exact"', show_revisions?: boolean, on_mode_changed?: fun(mode:string) }
function DocLensView:new(path, opts)
  DocLensView.super.new(self)
  opts = opts or {}

  self.scrollable = true
  view_seq = view_seq + 1
  self.view_id = view_seq
  self.path = common.normalize_path(path)
  local kind, ext = DocLensView.get_kind(self.path)
  self.kind = kind or "word_ooxml"
  self.ext = ext or "docx"
  self.is_pdf = (self.kind == "pdf")
  self.is_presentation = (self.kind == "pres_ooxml" or self.kind == "pres_convert")

  self.mode = self.is_pdf and "exact" or (opts.mode == "exact" and "exact" or "reading")
  self.show_revisions = opts.show_revisions == true
  self.on_mode_changed = opts.on_mode_changed

  self.signature = nil
  self.stat_signature = exact_backend.quick_stat_sig(self.path)
  self.last_watch_check = system.get_time()

  self.loading = false
  self.loading_message = ""
  self.error_message = nil
  self.load_generation = 0

  -- Live progress state
  self.progress_pct = 0
  self.display_progress = 0
  self.progress_indeterminate = false
  self.progress_stage = ""
  self.progress_page = 0
  self.progress_total = 0
  self.progress_start_time = 0
  self.bg_rendering = false

  -- Reading mode state
  self.unzip_dir = nil
  self.converted_docx = nil
  self.md_view = nil
  self.parse_stats = nil
  self.outline = {}
  self.reading_ready = false

  -- Exact layout mode state
  self.exact_pages = {}
  self.exact_pages_map = {}
  self.exact_anchors = {}
  self.exact_pdf_path = self.is_pdf and self.path or nil
  self.exact_backend_used = nil
  self.exact_cache_hit = false
  self.exact_ready = false
  self.zoom_mode = opts.zoom_mode or "fit" -- "fit" | "fixed"
  self.zoom_scale = tonumber(opts.zoom_scale) or 1.0
  self.exact_content_w = 0
  self.exact_content_h = 0
  self.current_page = 1
  local restored_y = tonumber(opts.scroll_y)
  -- Keep workspace restoration separate from the live scroll and from mode
  -- synchronization. View:update clamps live scroll before content exists.
  self._restored_scroll_y = restored_y and restored_y > 0 and restored_y < math.huge and restored_y or nil
  self.pending_scroll_ratio = nil
  self.pending_scroll_sync = nil
  -- Active task handles & canvas memory tracking
  self.active_doc_handle = nil
  self.active_export_handle = nil
  self.active_render_handle = nil
  self.active_prefetch_handle = nil
  self.active_hd_handle = nil
  self.hd_rerender_due = nil
  self.hd_rerender_inflight = false
  self.hd_rerender_gen = 0
  self.viewport_render_due = nil
  self.viewport_render_gen = 0
  self.viewport_inflight = false
  self.viewport_requested_set = nil
  self.prefetch_inflight = false
  self.lru_clock = 0
  self.canvas_budget_override_bytes = nil
  self.canvas_resident_bytes = 0
  self.canvas_evictions = 0
  self.evicted_bytes_since_gc = 0
  self._last_vp_scroll_y = 0
  self._last_vp_scroll_to_y = 0

  -- Toolbar & error card interaction state
  self.toolbar_buttons = {}
  self.hovered_btn_id = nil
  self.error_buttons = {}
  self.hovered_err_btn_id = nil
  self._was_active_view = false

  register_active_view(self)
  exact_backend.retain_cache_dir(self.path)

  if opts.defer_load then
    self.deferred_load = true
  else
    self:start_current_mode(false)
  end
end

function DocLensView:cancel_active_tasks()
  for _, field in ipairs({
    "active_doc_handle",
    "active_export_handle",
    "active_render_handle",
    "active_prefetch_handle",
    "active_hd_handle",
  }) do
    local h = self[field]
    self[field] = nil
    if h and h.cancel then
      pcall(h.cancel, h)
    end
  end
end

function DocLensView:release_all_canvases()
  local had_bytes = self.canvas_resident_bytes or 0
  for _, p in ipairs(self.exact_pages or {}) do
    release_page_canvases(p)
  end
  self.canvas_resident_bytes = 0
  self.evicted_bytes_since_gc = 0
  if self.md_view and self.md_view.image_cache then
    self.md_view.image_cache = {}
  end
  if had_bytes >= 16 * 1024 * 1024 then
    collectgarbage("collect")
  else
    collectgarbage("step", 200)
  end
end

function DocLensView:dispose()
  if self._disposed then return end
  self._disposed = true
  self:leave_fullscreen()
  self:close_exact_text()
  self.load_generation = (self.load_generation or 0) + 1
  self.viewport_render_gen = (self.viewport_render_gen or 0) + 1
  self.hd_rerender_gen = (self.hd_rerender_gen or 0) + 1
  self.viewport_render_due = nil
  self.viewport_inflight = false
  self.prefetch_inflight = false
  self.viewport_requested_set = nil
  self.hd_rerender_due = nil
  self.hd_rerender_inflight = false
  self.loading = false
  self.bg_rendering = false
  self:cancel_exact_preload()
  self:cancel_active_tasks()
  self:release_all_canvases()
  unregister_active_view(self)
  arm_worker_release()
  exact_backend.release_cache_dir(self.path)
  if self.exact_pdf_path and not self._exact_slice_only then
    local still_used = false
    local target = common.normalize_path(self.exact_pdf_path)
    if PLATFORM == "Windows" then target = safe_lower(target) end
    for _, v in ipairs(active_views) do
      if v.exact_pdf_path then
        local other = common.normalize_path(v.exact_pdf_path)
        if PLATFORM == "Windows" then other = safe_lower(other) end
        if other == target then
          still_used = true
          break
        end
      end
    end
    if not still_used then
      exact_backend.release_pdf_handle(self.exact_pdf_path)
    end
  end
end

function DocLensView:try_close(do_close)
  self:dispose()
  DocLensView.super.try_close(self, do_close)
end

function DocLensView:toolbar_height()
  return common.round(34 * SCALE)
end

function DocLensView:exact_search_height()
  return self.mode == "exact" and self.exact_text and self.exact_text.find.open
    and common.round(29 * SCALE) or 0
end

function DocLensView:close_exact_text()
  if self.exact_text then self.exact_text:close(); self.exact_text = nil end
  self._exact_text_presented, self._exact_text_viewport_drawn = nil, nil
  self._exact_text_idle_since, self._exact_text_viewport = nil, nil
  self._pan_button, self._pan_space = nil, nil
end

function DocLensView:exact_text_signature()
  return table.concat({tostring(self.signature), tostring(self.exact_backend_used),
    tostring(exact_backend.quick_stat_sig(self.exact_pdf_path or "")),
    self.show_revisions and "markup" or "plain"}, ":")
end

function DocLensView:ensure_exact_text()
  if self:get_config().exact_text_layer == false or self.mode ~= "exact" or not self.exact_ready then return end
  if not self.exact_text then
    local cfg = self:get_config()
    local path = not self._exact_slice_only and self.exact_pdf_path or nil
    self.exact_text = ExactText.new(self, tr, path, {
      cache_dir = exact_backend.cache_dir_for(self.path),
      signature = path and self:exact_text_signature(),
      pdfium_path = cfg.pdfium_path,
      -- Explicit requests can bypass idle, but never the first real frame.
      can_start = function() return self:get_config().exact_text_layer ~= false and self._exact_text_presented end,
    })
  end
  return self.exact_text
end

local EXACT_TEXT_IDLE = 0.35

function DocLensView:drop_exact_text()
  if not self.exact_text then return end
  self:close_exact_search()
  self.exact_text:close()
  self.exact_text = nil
  self._exact_text_idle_since = nil
  core.redraw = true
end

function DocLensView.update_acceleration_setting(name, enabled)
  if enabled == true then return end
  for _, view in ipairs(active_views) do
    if name == "text_layer" then view:drop_exact_text()
    elseif name == "preload" and view.mode == "reading" then view:cancel_exact_preload() end
  end
end

function DocLensView:update_exact_text()
  if self:get_config().exact_text_layer == false then
    self:drop_exact_text()
    return
  end
  if self._exact_slice_only then return end
  if self.exact_text then
    self.exact_text:visible(self:get_visible_page_indices())
    return
  end
  local now = system.get_time()
  local scroll = self.scroll
  local x, y, tx, ty = scroll.x, scroll.y, scroll.to.x, scroll.to.y
  local w, h, zoom = self.size.x, self.size.y, self.zoom_scale
  local last = self._exact_text_viewport
  if not last or last.x ~= x or last.y ~= y or last.tx ~= tx or last.ty ~= ty
      or last.w ~= w or last.h ~= h or last.zoom ~= zoom or last.mode ~= self.zoom_mode then
    self._exact_text_viewport = { x=x, y=y, tx=tx, ty=ty, w=w, h=h, zoom=zoom, mode=self.zoom_mode }
    self._exact_text_idle_since = nil
  end
  if not self._exact_text_presented or not self._exact_text_viewport_drawn
      or self.bg_rendering or self.viewport_inflight or self.viewport_render_due
      or self._pan_button or self:scrollbar_dragging() or self.hd_rerender_due or self.hd_rerender_inflight
      or math.abs(x-tx) > 0.5 or math.abs(y-ty) > 0.5 then
    self._exact_text_idle_since = nil
    return
  end
  self._exact_text_idle_since = self._exact_text_idle_since or now
  local remaining = EXACT_TEXT_IDLE - (now - self._exact_text_idle_since)
  if remaining <= 0 then
    local text = self:ensure_exact_text()
    if text then text:visible(self:get_visible_page_indices()) end
  elseif core.request_update then
    core.request_update(remaining)
  else
    core.redraw = true
  end
end

function DocLensView:open_exact_search()
  if self:get_config().exact_text_layer == false then
    core.log(tr("Exact Layout text layer is disabled in DocLens settings."))
    return
  end
  local t = self:ensure_exact_text()
  if t then
    local anchor = self:exact_zoom_anchor()
    t:open_search()
    self:layout_exact_pages()
    self:restore_exact_zoom_anchor(anchor)
  end
end

function DocLensView:close_exact_search()
  local t = self.exact_text
  if t and t.find.open then
    local anchor = self:exact_zoom_anchor()
    t:close_search()
    self:layout_exact_pages()
    self:restore_exact_zoom_anchor(anchor)
    return true
  end
end

function DocLensView:on_text_input(text)
  return self.exact_text and self.exact_text:input(text)
end

function DocLensView:on_ime_text_editing(text)
  if self.exact_text and self.exact_text.find.open then
    self.exact_text.find.composition = text
    core.redraw = true
    return true
  end
end

function DocLensView:get_name()
  local name = self.path and (self.path:match("([^/\\]+)$") or common.basename(self.path)) or "DocLens"
  if self.is_pdf then
    return name
  end
  local tag = (self.mode == "exact") and tr("Exact") or tr("Reading")
  return string.format("%s [%s]", name, tag)
end

function DocLensView:get_state()
  if not self.path then return nil end
  local live_view = self.mode == "reading" and self.md_view or self
  local scroll_y = self._restored_scroll_y or live_view.scroll.to.y
  return {
    path = self.path,
    mode = self.mode,
    show_revisions = self.show_revisions,
    zoom_mode = self.zoom_mode,
    zoom_scale = self.zoom_scale,
    scroll_y = scroll_y,
  }
end

function DocLensView.from_state(state)
  if type(state) ~= "table" or not state.path then return nil end
  local info = system.get_file_info(state.path)
  if not info or info.type ~= "file" then return nil end
  return DocLensView(state.path, {
    mode = state.mode,
    show_revisions = state.show_revisions,
    zoom_mode = state.zoom_mode or "fit",
    zoom_scale = tonumber(state.zoom_scale) or 1.0,
    scroll_y = state.scroll_y,
    defer_load = true,
  })
end

function DocLensView:get_config()
  return config.plugins.doclens or {}
end

local function normalize_anchor_text(s)
  if type(s) ~= "string" then return "" end
  return s:gsub("[%`%*%_]+", "")
    :gsub("%s+", " ")
    :gsub("^%s+", "")
    :gsub("%s+$", "")
    :gsub("%u", string.lower)
end

local function anchor_text_matches(na, nb)
  if na == "" or nb == "" then return false end
  if na == nb then return true end
  local min_len = math.min(#na, #nb)
  if min_len >= 12 and na:sub(1, min_len) == nb:sub(1, min_len) then
    return true
  end
  if min_len >= 12 and (na:find(nb, 1, true) or nb:find(na, 1, true)) then
    return true
  end
  return false
end

local function interpolate_scroll_pairs(pairs, src_val, src_key, dst_key)
  local n = #pairs
  if n < 2 then return nil end
  if src_val <= pairs[1][src_key] then
    return pairs[1][dst_key]
  end
  if src_val >= pairs[n][src_key] then
    return pairs[n][dst_key]
  end
  for i = 1, n - 1 do
    local a = pairs[i]
    local b = pairs[i + 1]
    if src_val >= a[src_key] and src_val <= b[src_key] then
      local span = b[src_key] - a[src_key]
      local t = (span > 1e-6) and ((src_val - a[src_key]) / span) or 0
      return a[dst_key] + t * (b[dst_key] - a[dst_key])
    end
  end
  return pairs[n][dst_key]
end

function DocLensView:update_current_page()
  local pages = self.exact_pages
  if not pages or #pages == 0 then return end
  local _, _, _, bh = self:get_content_bounds()
  local view_h = (bh and bh > 0) and bh or 700
  local view_mid = (self.scroll and self.scroll.y or 0) + view_h * 0.35
  local cur = 1
  for i, p in ipairs(pages) do
    if view_mid >= (p.y_offset or 0) then
      cur = i
    else
      break
    end
  end
  self.current_page = cur
end

function DocLensView:get_scroll_ratio()
  if self.mode == "reading" and self.md_view then
    local max_y = math.max(1, self.md_view:get_scrollable_size() - self.md_view.size.y)
    return common.clamp(self.md_view.scroll.to.y / max_y, 0, 1)
  elseif self.mode == "exact" then
    local th = self:toolbar_height()
    local max_y = math.max(1, (self.exact_content_h or 0) - math.max(1, self.size.y - th))
    return common.clamp(self.scroll.to.y / max_y, 0, 1)
  end
  return 0
end

function DocLensView:apply_scroll_ratio(ratio)
  if not ratio or ratio < 0 then return end
  if self.mode == "reading" and self.md_view and self.md_view:is_ready() then
    local max_y = math.max(0, self.md_view:get_scrollable_size() - self.md_view.size.y)
    local target = ratio * max_y
    self.md_view.scroll.y = target
    self.md_view.scroll.to.y = target
    self.pending_scroll_ratio = nil
    self.pending_scroll_sync = nil
  elseif self.mode == "exact" and self.exact_ready then
    local th = self:toolbar_height()
    local max_y = math.max(0, (self.exact_content_h or 0) - math.max(1, self.size.y - th))
    local target = ratio * max_y
    self.scroll.y = target
    self.scroll.to.y = target
    self:update_current_page()
    self.pending_scroll_ratio = nil
    self.pending_scroll_sync = nil
  end
end

function DocLensView:get_reading_heading_positions()
  local mv = self.md_view
  if not mv or not mv:is_ready() or type(mv.blocks) ~= "table" then
    return {}, 1
  end
  self:sync_md_geometry()
  if (mv.size and mv.size.x or 0) > 0 and mv.update then
    pcall(mv.update, mv)
  end
  local total_h = mv:get_scrollable_size()
  local md_max_y = math.max(1, total_h - (mv.size and mv.size.y or 0))
  local headings = {}
  local has_headings = false
  for _, block in ipairs(mv.blocks) do
    if block.type == "heading" and normalize_anchor_text(block.text) ~= "" then
      has_headings = true
      break
    end
  end
  do
    -- Broken TOCs can refer to ordinary paragraphs. On a cold switch use
    -- the parser's TOC titles, before the repaired PDF anchors exist.
    local candidates, seen = {}, {}
    local anchors = self.exact_anchors
    for _, title in ipairs(self.reading_toc_titles or {}) do
      local key = normalize_anchor_text(title)
      if key ~= "" then candidates[key] = {text = title} end
    end
    for _, anchor in ipairs(anchors or {}) do
      local title = anchor.text or anchor.title
      local key = normalize_anchor_text(title)
      if key ~= "" then candidates[key] = {text = title, level = anchor.level} end
    end
    if next(candidates) then
      local virtual = mv.layout and mv.layout.virtualized and mv.virtual_metrics
      local y = 0
      for i, block in ipairs(mv.blocks) do
        local key = block.type == "paragraph" and normalize_anchor_text(block.text)
        if key and candidates[key] then seen[key] = seen[key] == nil and y or false end
        if virtual then y = y + ((virtual.steps and virtual.steps[i]) or virtual.estimate or 48) end
      end
      if not virtual then
        local lines = {}
        for _, cmd in ipairs(mv.layout and mv.layout.commands or {}) do
          if cmd.type == "text" and cmd.fragments then
            local parts = {}
            for _, frag in ipairs(cmd.fragments) do parts[#parts + 1] = frag.text or "" end
            local key = normalize_anchor_text(table.concat(parts))
            if seen[key] then lines[key] = lines[key] == nil and (cmd.y or 0) or false end
          end
        end
        seen = lines
      end
      for key, pos in pairs(seen) do
        if pos then
          headings[#headings + 1] = { level = candidates[key].level or 1, text = candidates[key].text,
            norm = key, y = pos, exact_title = true }
        end
      end
    end
  end
  if not has_headings then
    table.sort(headings, function(a, b) return a.y < b.y end)
    return headings, md_max_y
  end

  if mv.layout and mv.layout.virtualized and mv.virtual_metrics then
    local m = mv.virtual_metrics
    local est = m.estimate or 48
    local offset_y = 0
    for idx, block in ipairs(mv.blocks) do
      local step = (m.steps and m.steps[idx]) or est
      if block.type == "heading" then
        local txt = block.text or ""
        local norm = normalize_anchor_text(txt)
        if norm ~= "" then
          headings[#headings + 1] = {
            level = block.level or 1,
            text = txt,
            norm = norm,
            y = offset_y,
          }
        end
      end
      offset_y = offset_y + step
    end
  else
    local block_headings = {}
    for _, block in ipairs(mv.blocks) do
      if block.type == "heading" then
        local txt = block.text or ""
        local norm = normalize_anchor_text(txt)
        if norm ~= "" then
          block_headings[#block_headings + 1] = {
            level = block.level or 1,
            text = txt,
            norm = norm,
          }
        end
      end
    end
    local h_idx = 1
    local cmds = (mv.layout and mv.layout.commands) or {}
    local wrap_look, wrap_acc, wrap_y = nil, nil, nil
    for _, cmd in ipairs(cmds) do
      if h_idx > #block_headings then break end
      if cmd.type == "text" and cmd.fragments then
        local parts = {}
        for _, frag in ipairs(cmd.fragments) do
          if frag.text and frag.text ~= "" then
            parts[#parts + 1] = frag.text
          end
        end
        local line_norm = normalize_anchor_text(table.concat(parts))
        if line_norm ~= "" then
          local matched_look = nil
          if wrap_look and wrap_look >= h_idx and wrap_look <= math.min(#block_headings, h_idx + 2) then
            local target = block_headings[wrap_look]
            local joined = wrap_acc .. " " .. line_norm
            if joined == target.norm or (#joined >= 6 and target.norm:sub(1, #joined) == joined) then
              wrap_acc = joined
              if joined == target.norm or #joined >= math.min(12, #target.norm) then
                matched_look = wrap_look
              end
            else
              wrap_look, wrap_acc, wrap_y = nil, nil, nil
            end
          end
          if not matched_look and not wrap_look then
            for look = h_idx, math.min(#block_headings, h_idx + 2) do
              local target = block_headings[look]
              if line_norm == target.norm or (#line_norm >= 6 and target.norm:sub(1, #line_norm) == line_norm) then
                matched_look = look
                wrap_y = cmd.y or 0
                break
              elseif #line_norm >= 2 and #target.norm > #line_norm and target.norm:sub(1, #line_norm) == line_norm then
                wrap_look = look
                wrap_acc = line_norm
                wrap_y = cmd.y or 0
                break
              end
            end
          end
          if matched_look then
            local target = block_headings[matched_look]
            headings[#headings + 1] = {
              level = target.level,
              text = target.text,
              norm = target.norm,
              y = wrap_y or cmd.y or 0,
            }
            h_idx = matched_look + 1
            wrap_look, wrap_acc, wrap_y = nil, nil, nil
          end
        end
      elseif cmd.type == "rect" then
        wrap_look, wrap_acc, wrap_y = nil, nil, nil
      end
    end
  end

  table.sort(headings, function(a, b) return a.y < b.y end)
  return headings, md_max_y
end

function DocLensView:build_scroll_anchor_pairs(reading_headings_override, reading_max_override)
  local reading_headings, reading_max_y
  if reading_headings_override and #reading_headings_override > 0 then
    reading_headings = reading_headings_override
    reading_max_y = math.max(1, reading_max_override or 1)
  else
    reading_headings, reading_max_y = self:get_reading_heading_positions()
  end

  local th = self:toolbar_height()
  local exact_max_y = math.max(1, (self.exact_content_h or 0) - math.max(1, self.size.y - th))
  local matched = {}

  if #reading_headings > 0 and #self.exact_pages > 0 then
    if type(self.exact_anchors) == "table" and #self.exact_anchors > 0 then
      local ei = 1
      for _, rh in ipairs(reading_headings) do
        if ei > #self.exact_anchors then break end
        local limit = rh.exact_title and #self.exact_anchors or math.min(#self.exact_anchors, ei + 7)
        for j = ei, limit do
          local ea = self.exact_anchors[j]
          local key = normalize_anchor_text(ea.text)
          if rh.norm == key or (not rh.exact_title and anchor_text_matches(rh.norm, key)) then
            local p = self.exact_pages_map[tonumber(ea.page) or 0]
            if p then
              local ey = (p.y_offset or 0) + common.clamp(tonumber(ea.y_ratio) or 0, 0, 1) * (p.target_h or p.orig_h or 0)
              matched[#matched + 1] = { reading_y = rh.y, exact_y = ey }
            end
            ei = j + 1
            break
          end
        end
      end
    end

    if #matched == 0 and type(self.outline) == "table" and #self.outline > 0 then
      local max_hint = 1
      for _, o in ipairs(self.outline) do
        if (o.page_hint or 1) > max_hint then
          max_hint = o.page_hint
        end
      end
      if max_hint > 1 then
        local oi = 1
        local total_pages = #self.exact_pages
        for _, rh in ipairs(reading_headings) do
          if oi > #self.outline then break end
          local limit = math.min(#self.outline, oi + 7)
          for j = oi, limit do
            local o = self.outline[j]
            if anchor_text_matches(rh.norm, normalize_anchor_text(o.title)) then
              local hint = o.page_hint or 1
              local pg
              if math.abs(total_pages - max_hint) <= 2 then
                pg = common.clamp(hint, 1, total_pages)
              else
                pg = common.clamp(1 + math.floor(((hint - 1) / math.max(1, max_hint - 1)) * (total_pages - 1) + 0.5), 1, total_pages)
              end
              local p = self.exact_pages_map[pg]
              if p then
                matched[#matched + 1] = { reading_y = rh.y, exact_y = (p.y_offset or 0) }
              end
              oi = j + 1
              break
            end
          end
        end
      end
    end
  end

  local pairs = { { reading_y = 0, exact_y = 0 } }
  for _, m in ipairs(matched) do
    local ry = common.clamp(m.reading_y, 0, reading_max_y)
    local ey = common.clamp(m.exact_y, 0, exact_max_y)
    local last = pairs[#pairs]
    if ry > last.reading_y and ey > last.exact_y and ry < reading_max_y and ey < exact_max_y then
      pairs[#pairs + 1] = { reading_y = ry, exact_y = ey }
    end
  end
  local last = pairs[#pairs]
  if reading_max_y > last.reading_y or exact_max_y > last.exact_y then
    pairs[#pairs + 1] = {
      reading_y = math.max(reading_max_y, last.reading_y),
      exact_y = math.max(exact_max_y, last.exact_y),
    }
  end
  return pairs, reading_max_y, exact_max_y
end

function DocLensView:capture_scroll_sync()
  local ratio = self:get_scroll_ratio()
  local state = {
    from = self.mode,
    ratio = ratio,
  }
  if self.mode == "reading" and self.md_view then
    local sy = self.md_view.scroll and (self.md_view.scroll.to.y or self.md_view.scroll.y) or 0
    local sx = self.md_view.scroll and (self.md_view.scroll.to.x or self.md_view.scroll.x) or 0
    state.reading_y = sy
    state.reading_x = sx
    if self.md_view:is_ready() then
      local headings, r_max = self:get_reading_heading_positions()
      state.reading_headings = headings
      state.reading_max_y = r_max
      if sy > 1 then
        for _, h in ipairs(headings) do
          if h.y > sy + 8 * SCALE then break end
          state.focus_heading = h.text
        end
      end
    end
  elseif self.mode == "exact" and self.exact_ready and #self.exact_pages > 0 then
    local sy = self.scroll and (self.scroll.to.y or self.scroll.y) or 0
    local sx = self.scroll and (self.scroll.to.x or self.scroll.x) or 0
    state.exact_y = sy
    state.exact_x = sx
    local p = self.exact_pages[common.clamp(self.current_page or 1, 1, #self.exact_pages)]
    if p then
      state.exact_page = p.index
      state.exact_page_ratio = common.clamp((sy - (p.y_offset or 0)) / math.max(1, p.target_h or p.orig_h or 1), -0.1, 1.0)
    end
  end
  return state
end

function DocLensView:apply_scroll_sync(sync_state)
  if type(sync_state) ~= "table" then return end
  if self.mode == "reading" then
    if not (self.md_view and self.md_view:is_ready()) then return end
    self:sync_md_geometry()
    local target = nil
    local _, reading_max_y = self:get_reading_heading_positions()
    if sync_state.from == "reading" and sync_state.reading_y ~= nil then
      target = sync_state.reading_y
      if sync_state.reading_x ~= nil then
        local mv = self.md_view
        local max_x = math.max(0, (mv:get_h_scrollable_size() or 0) - (mv.size and mv.size.x or 0))
        local tx = common.clamp(sync_state.reading_x, 0, max_x)
        mv.scroll.x = tx
        mv.scroll.to.x = tx
      end
    elseif sync_state.from == "exact" and self.exact_ready and #self.exact_pages > 0 then
      local src_exact_y = sync_state.exact_y or 0
      if sync_state.exact_page and self.exact_pages_map[sync_state.exact_page] then
        local p = self.exact_pages_map[sync_state.exact_page]
        src_exact_y = (p.y_offset or 0) + (sync_state.exact_page_ratio or 0) * (p.target_h or p.orig_h or 1)
      end
      local pairs = self:build_scroll_anchor_pairs(nil, nil)
      if #pairs >= 3 then
        target = interpolate_scroll_pairs(pairs, src_exact_y, "exact_y", "reading_y")
      end
    end
    if target == nil then
      target = (sync_state.ratio or 0) * reading_max_y
    end
    target = common.clamp(target, 0, reading_max_y)
    self.md_view.scroll.y = target
    self.md_view.scroll.to.y = target
    self.pending_scroll_sync = nil
    self.pending_scroll_ratio = nil
  elseif self.mode == "exact" then
    if not (self.exact_ready and #self.exact_pages > 0) then return end
    local th = self:toolbar_height()
    local exact_max_y = math.max(0, (self.exact_content_h or 0) - math.max(1, self.size.y - th))
    local target = nil
    if sync_state.from == "exact" and sync_state.exact_y ~= nil then
      target = sync_state.exact_y
      if sync_state.exact_x ~= nil then
        local max_x = math.max(0, (self.exact_content_w or 0) - (self.size and self.size.x or 0))
        local tx = common.clamp(sync_state.exact_x, 0, max_x)
        self.scroll.x = tx
        self.scroll.to.x = tx
      end
    elseif sync_state.from == "reading" and sync_state.reading_y ~= nil then
      local pairs = self:build_scroll_anchor_pairs(sync_state.reading_headings, sync_state.reading_max_y)
      if #pairs >= 3 then
        target = interpolate_scroll_pairs(pairs, sync_state.reading_y, "reading_y", "exact_y")
      end
    end
    if target == nil then
      target = (sync_state.ratio or 0) * exact_max_y
    end
    target = common.clamp(target, 0, exact_max_y)
    self.scroll.y = target
    self.scroll.to.y = target
    self:update_current_page()
    self.pending_scroll_sync = nil
    self.pending_scroll_ratio = nil
  end
end

-- Apply once, after update has established real viewport and content geometry.
function DocLensView:apply_restored_scroll()
  local y = self._restored_scroll_y
  if y == nil or self.size.x <= 0 or self.size.y <= self:toolbar_height() then return false end
  local target = self
  if self.mode == "reading" then
    target = self.md_view
    if not (self.reading_ready and target and target:is_ready()) then return false end
  elseif not self.exact_ready or self.exact_content_h <= 0 then
    return false
  end
  local height = target:get_scrollable_size()
  if height <= 0 or (target ~= self and not target:is_ready()) then return false end
  y = common.clamp(y, 0, math.max(0, height - target.size.y))
  target.scroll.y, target.scroll.to.y = y, y
  self._restored_scroll_y = nil
  self.pending_scroll_sync = nil
  self.pending_scroll_ratio = nil
  return true
end

function DocLensView:note_scroll_input(target, previous_y, intentional)
  if self._restored_scroll_y and (intentional or target.scroll.to.y ~= previous_y) then
    self._restored_scroll_y = nil
  end
end

function DocLensView:sync_md_geometry()
  if not self.md_view then return end
  local th = self:toolbar_height()
  self.md_view.position.x = self.position.x
  self.md_view.position.y = self.position.y + th
  self.md_view.size.x = self.size.x
  self.md_view.size.y = math.max(0, self.size.y - th)
end

function DocLensView:attach_markdown(md_text, unzip_dir)
  local prev_scroll_y = self.md_view and (self.md_view.scroll.to.y or self.md_view.scroll.y) or 0
  local prev_scroll_x = self.md_view and (self.md_view.scroll.to.x or self.md_view.scroll.x) or 0
  local mv = MarkdownView({ text = md_text, title = self:get_name() })
  md_layout.attach(mv)
  local norm_unzip = common.normalize_path(unzip_dir)

  -- Restrict relative image/link resolution strictly to this document's unpacked directory
  function mv:resolve_project_link(url)
    local target = url and url:match("^[^#?]+")
    if not target or target == "" or target:match("^[%a][%w+.-]*:") then
      return nil
    end
    local abs_target = common.normalize_path(norm_unzip .. PATHSEP .. target)
    if not abs_target or not common.path_belongs_to(abs_target, norm_unzip) then
      return nil
    end
    local info = system.get_file_info(abs_target)
    if info and info.type == "file" then
      return abs_target
    end
    return nil
  end

  self.md_view = mv
  self:sync_md_geometry()
  if prev_scroll_y > 0 and not self._restored_scroll_y
     and not self.pending_scroll_sync and not self.pending_scroll_ratio then
    if mv:is_ready() then
      mv.scroll.y = prev_scroll_y
      mv.scroll.to.y = prev_scroll_y
      mv.scroll.x = prev_scroll_x
      mv.scroll.to.x = prev_scroll_x
    else
      self.pending_scroll_sync = {
        from = "reading",
        reading_y = prev_scroll_y,
        reading_x = prev_scroll_x,
        ratio = 0,
      }
    end
  end
end

function DocLensView:parse_and_mount_ooxml(archive_path, parser_mod, marker_xml, force_unzip)
  local cache_dir = exact_backend.cache_dir_for(self.path)
  local unzip_dir = cache_dir .. PATHSEP .. "unzipped"
  local sig_file = unzip_dir .. PATHSEP .. ".doclens_sig"

  local need_unzip = force_unzip == true
  if not need_unzip then
    local fh = io.open(sig_file, "rb")
    local existing_sig = fh and fh:read("*a")
    if fh then fh:close() end
    local doc_info = system.get_file_info(unzip_dir .. "/" .. marker_xml)
    if existing_sig ~= self.signature or not doc_info then
      need_unzip = true
    end
  end

  if need_unzip then
    local ok_u, uerr = docx_parser.unzip(archive_path, unzip_dir)
    if not ok_u then
      return false, uerr
    end
    local tmp_sig = sig_file .. ".tmp"
    local fh = io.open(tmp_sig, "wb")
    if fh then
      fh:write(self.signature or "")
      fh:flush()
      fh:close()
      pcall(os.remove, sig_file)
      pcall(os.rename, tmp_sig, sig_file)
    end
  end

  local parsed, perr = parser_mod.unpacked_to_markdown(unzip_dir, {
    show_revisions = self.show_revisions,
  })
  if not parsed then
    return false, perr
  end

  self.unzip_dir = unzip_dir
  self.parse_stats = parsed.stats
  self.outline = parsed.outline or {}
  self.reading_toc_titles = parsed.toc_titles
  self:attach_markdown(parsed.markdown, unzip_dir)
  self.reading_ready = true
  return true
end

function DocLensView:parse_and_mount_docx(docx_path, force_unzip)
  return self:parse_and_mount_ooxml(docx_path, docx_parser, "word/document.xml", force_unzip)
end

function DocLensView:parse_and_mount_pptx(pptx_path, force_unzip)
  return self:parse_and_mount_ooxml(pptx_path, pptx_parser, "ppt/presentation.xml", force_unzip)
end

function DocLensView:load_reading_mode(force)
  self:cancel_active_tasks()
  local gen = self.load_generation + 1
  self.load_generation = gen
  self.error_message = nil
  self.bg_rendering = false

  if self.kind == "word_ooxml" or self.kind == "pres_ooxml" then
    local fmt = docx_parser.detect_format(self.path)
    if fmt == "ole" then
      self.loading = false
      self.error_message = (self.ext == "docx")
        and tr("This .docx file is encrypted / password-protected and cannot be opened without a password.")
        or tr("This file is encrypted / password-protected and cannot be opened without a password.")
      core.redraw = true
      return
    end
  end

  self.loading = true
  self.loading_message = tr("Loading Reading Mode...")
  self.progress_pct = 20
  self.display_progress = 20
  self.progress_stage = "reading"
  self.progress_start_time = system.get_time()
  core.redraw = true

  local cfg = self:get_config()
  core.add_thread(function()
    if self.load_generation ~= gen then return end
    local source_pkg = self.path
    if self.kind == "word_convert" or self.kind == "pres_convert" then
      local is_pres = (self.kind == "pres_convert")
      self.loading_message = is_pres
        and tr("Converting presentation for Reading Mode...")
        or tr("Converting document for Reading Mode...")
      self.progress_stage = "exporting_pdf"
      core.redraw = true
      local done, conv_path, conv_err = false, nil, nil
      local fn = is_pres and exact_backend.convert_pres_to_pptx or exact_backend.convert_doc_to_docx
      local dh = fn(self.path, {
        backend = cfg.exact_backend or "auto",
        force = force,
      }, function(out_path, err)
        self.active_doc_handle = nil
        conv_path, conv_err = out_path, err
        done = true
      end)
      if not done and self.load_generation == gen then
        self.active_doc_handle = dh
      end
      while not done do
        coroutine.yield(0.03)
        if self.load_generation ~= gen then return end
      end
      if not conv_path then
        self.loading = false
        self.error_message = conv_err or (is_pres and tr("Failed to convert presentation file.") or tr("Failed to convert document file."))
        core.redraw = true
        return
      end
      source_pkg = conv_path
      self.converted_docx = conv_path
    end

    local ok, err
    if self.is_presentation then
      ok, err = self:parse_and_mount_pptx(source_pkg, force)
    else
      ok, err = self:parse_and_mount_docx(source_pkg, force)
    end
    if self.load_generation ~= gen then return end
    self.loading = false
    self.progress_pct = 100
    if not ok then
      self.error_message = err or tr("Failed to parse document.")
    elseif self.pending_scroll_sync or self.pending_scroll_ratio then
      if self.md_view and self.md_view:is_ready() then
        if self.pending_scroll_sync then
          self:apply_scroll_sync(self.pending_scroll_sync)
        elseif self.pending_scroll_ratio then
          self:apply_scroll_ratio(self.pending_scroll_ratio)
        end
      else
        core.add_thread(function()
          for _ = 1, 100 do
            if self.load_generation ~= gen then return end
            if self.md_view and self.md_view:is_ready() then break end
            coroutine.yield(0.02)
          end
          if self.load_generation ~= gen then return end
          if self.pending_scroll_sync then
            self:apply_scroll_sync(self.pending_scroll_sync)
          elseif self.pending_scroll_ratio then
            self:apply_scroll_ratio(self.pending_scroll_ratio)
          end
          core.redraw = true
        end)
      end
    end
    core.redraw = true
  end)
end

--------------------------------------------------------------------------------
-- V2 Byte-Budget Page Canvas LRU & Viewport-First Page Scheduler
--------------------------------------------------------------------------------
function DocLensView:get_canvas_budget_bytes()
  if type(self.canvas_budget_override_bytes) == "number" and self.canvas_budget_override_bytes > 0 then
    return self.canvas_budget_override_bytes
  end
  local mb = tonumber(self:get_config().canvas_memory_budget_mb) or 128
  return math.max(16, mb) * 1024 * 1024
end

function DocLensView.page_canvas_bytes(p)
  local total = 0
  if p.image then
    total = total + (p.img_w or p.orig_w or 0) * (p.img_h or p.orig_h or 0) * 4
  end
  if p.hd_image then
    total = total + (p.hd_w or 0) * (p.hd_h or 0) * 4
  end
  if p.scaled_image and p.scaled_image ~= p.image and p.scaled_image ~= p.hd_image then
    total = total + (p.scaled_w or 0) * (p.scaled_h or 0) * 4
  end
  return total
end

function DocLensView:touch_page_lru(p)
  if not p then return end
  global_lru_clock = global_lru_clock + 1
  self.lru_clock = global_lru_clock
  p.last_used = global_lru_clock
end

function DocLensView.get_global_canvas_budget_bytes()
  if type(global_budget_override_bytes) == "number" and global_budget_override_bytes > 0 then
    return global_budget_override_bytes
  end
  local mb = tonumber((config.plugins.doclens or {}).global_canvas_memory_budget_mb) or 256
  return math.max(32, mb) * 1024 * 1024
end

function DocLensView.set_global_canvas_budget_override(bytes)
  if type(bytes) == "number" and bytes > 0 then
    global_budget_override_bytes = bytes
  else
    global_budget_override_bytes = nil
  end
end

function DocLensView.get_global_canvas_stats()
  local total = 0
  local resident_pages = 0
  for _, vw in ipairs(active_views) do
    local vt = 0
    for _, p in ipairs(vw.exact_pages or {}) do
      local b = DocLensView.page_canvas_bytes(p)
      if b > 0 then
        vt = vt + b
        resident_pages = resident_pages + 1
      end
    end
    vw.canvas_resident_bytes = vt
    total = total + vt
  end
  return {
    resident_bytes = total,
    budget_bytes = DocLensView.get_global_canvas_budget_bytes(),
    resident_pages = resident_pages,
    view_count = #active_views,
    evictions = global_canvas_evictions,
  }
end

function DocLensView.enforce_global_canvas_lru(active_view, pinned_set)
  local budget = DocLensView.get_global_canvas_budget_bytes()
  local total = 0
  local candidates = {}

  for _, vw in ipairs(active_views) do
    local is_active = (vw == active_view)
    local vis_map = nil
    if not is_active and vw.exact_ready and #(vw.exact_pages or {}) > 0 then
      local vis = vw:get_visible_page_indices()
      vis_map = {}
      for _, idx in ipairs(vis) do
        vis_map[idx] = true
      end
    end
    local vt = 0
    for _, p in ipairs(vw.exact_pages or {}) do
      local b = DocLensView.page_canvas_bytes(p)
      vt = vt + b
      if b > 0 then
        local is_pinned = is_active and pinned_set and pinned_set[p.index]
        if not is_pinned then
          local tier = is_active and 3 or ((vis_map and vis_map[p.index]) and 2 or 1)
          candidates[#candidates + 1] = {
            view = vw,
            page = p,
            tier = tier,
            last_used = p.last_used or 0,
          }
        end
      end
    end
    vw.canvas_resident_bytes = vt
    total = total + vt
  end

  if total <= budget or #candidates == 0 then
    return
  end

  table.sort(candidates, function(a, b)
    if a.tier ~= b.tier then
      return a.tier < b.tier
    end
    return a.last_used < b.last_used
  end)

  local freed = 0
  for _, item in ipairs(candidates) do
    if total <= budget then break end
    local p = item.page
    local vw = item.view
    local b = DocLensView.page_canvas_bytes(p)
    if b > 0 then
      release_page_canvases(p)
      total = total - b
      freed = freed + b
      vw.canvas_resident_bytes = math.max(0, (vw.canvas_resident_bytes or 0) - b)
      vw.canvas_evictions = (vw.canvas_evictions or 0) + 1
      global_canvas_evictions = global_canvas_evictions + 1
    end
  end

  if freed > 0 then
    global_evicted_since_gc = global_evicted_since_gc + freed
    if global_evicted_since_gc >= 32 * 1024 * 1024 then
      global_evicted_since_gc = 0
      collectgarbage("collect")
    end
  end
end

function DocLensView:get_canvas_memory_stats()
  local total = 0
  local resident = 0
  for _, p in ipairs(self.exact_pages or {}) do
    local b = DocLensView.page_canvas_bytes(p)
    if b > 0 then
      total = total + b
      resident = resident + 1
    end
  end
  self.canvas_resident_bytes = total
  return {
    resident_bytes = total,
    budget_bytes = self:get_canvas_budget_bytes(),
    resident_pages = resident,
    evictions = self.canvas_evictions or 0,
  }
end

function DocLensView:enforce_canvas_lru(pinned_set)
  local budget = self:get_canvas_budget_bytes()
  local total = 0
  local candidates = {}
  for _, p in ipairs(self.exact_pages or {}) do
    local b = DocLensView.page_canvas_bytes(p)
    total = total + b
    if b > 0 and not (pinned_set and pinned_set[p.index]) then
      candidates[#candidates + 1] = p
    end
  end

  if total <= budget or #candidates == 0 then
    self.canvas_resident_bytes = total
    DocLensView.enforce_global_canvas_lru(self, pinned_set)
    return
  end

  table.sort(candidates, function(a, b)
    return (a.last_used or 0) < (b.last_used or 0)
  end)

  local freed = 0
  for _, p in ipairs(candidates) do
    if total <= budget then break end
    local b = DocLensView.page_canvas_bytes(p)
    if b > 0 then
      release_page_canvases(p)
      total = total - b
      freed = freed + b
      self.canvas_evictions = (self.canvas_evictions or 0) + 1
      global_canvas_evictions = global_canvas_evictions + 1
    end
  end

  self.canvas_resident_bytes = total
  if freed > 0 then
    self.evicted_bytes_since_gc = (self.evicted_bytes_since_gc or 0) + freed
    global_evicted_since_gc = global_evicted_since_gc + freed
    if self.evicted_bytes_since_gc >= 32 * 1024 * 1024 or global_evicted_since_gc >= 32 * 1024 * 1024 then
      self.evicted_bytes_since_gc = 0
      global_evicted_since_gc = 0
      collectgarbage("collect")
    end
  end

  DocLensView.enforce_global_canvas_lru(self, pinned_set)
end

function DocLensView:get_visible_page_indices()
  local pages = self.exact_pages or {}
  if #pages == 0 then return {}, 1, 0 end
  local _, _, _, bh = self:get_content_bounds()
  local view_h = (bh and bh > 0) and bh or 700
  local sy = self.scroll and self.scroll.y or 0
  local margin = 80 * SCALE
  local top_bound = sy - margin
  local bot_bound = sy + view_h + margin

  local vis = {}
  local vstart, vend
  for _, p in ipairs(pages) do
    local p_top = p.y_offset or 0
    local p_bot = p_top + (p.target_h or p.orig_h or 0)
    if p_bot >= top_bound and p_top <= bot_bound then
      vis[#vis + 1] = p.index
      if not vstart or p.index < vstart then vstart = p.index end
      if not vend or p.index > vend then vend = p.index end
    end
  end
  if #vis == 0 then
    local fallback = common.clamp(self.current_page or 1, 1, #pages)
    return { fallback }, fallback, fallback
  end
  return vis, vstart, vend
end

function DocLensView:init_exact_placeholders(meta, render_scale)
  local pages = {}
  local pmap = {}
  local sizes = meta.page_sizes or {}
  local count = math.max(#sizes, meta.page_count or 0)
  for i = 1, count do
    local ps = sizes[i] or { w = 612, h = 792 }
    local pw = math.max(100, tonumber(ps.w) or 612)
    local ph = math.max(100, tonumber(ps.h) or 792)
    local ow = math.max(120, common.round(pw * render_scale))
    local oh = math.max(120, common.round(ph * render_scale))
    local rec = {
      index = i,
      pdf_w = pw,
      pdf_h = ph,
      orig_w = ow,
      orig_h = oh,
      target_w = ow,
      target_h = oh,
      y_offset = 0,
      png_path = nil,
      image = nil,
      img_w = 0,
      img_h = 0,
      hd_path = nil,
      hd_image = nil,
      hd_w = 0,
      hd_h = 0,
      scaled_image = nil,
      scaled_w = 0,
      scaled_h = 0,
      scaled_src = nil,
      last_used = 0,
    }
    pages[i] = rec
    pmap[i] = rec
  end
  self.exact_pages = pages
  self.exact_pages_map = pmap
  self.exact_anchors = (type(meta.anchors) == "table") and meta.anchors or {}
  self.canvas_resident_bytes = 0
  self:layout_exact_pages()
end

function DocLensView:attach_page_image(page_num, png_path, is_hd)
  local p = self.exact_pages_map[page_num]
  if not p or not png_path then return false end
  if is_hd then
    p.hd_path = png_path
  else
    p.png_path = png_path
  end

  local vis, vstart, vend = self:get_visible_page_indices()
  local near_min = math.max(1, (vstart or 1) - 2)
  local near_max = math.min(#self.exact_pages, (vend or 1) + 2)
  if page_num < near_min or page_num > near_max then
    return true
  end

  local img, lerr = canvas.load_image(png_path)
  if not img then
    core.warn("DocLens: failed to load page image %s: %s", tostring(png_path), tostring(lerr))
    return false
  end
  local iw, ih = img:get_size()
  self:touch_page_lru(p)
  if is_hd then
    p.hd_image = img
    p.hd_w = iw
    p.hd_h = ih
    p.scaled_image = nil
  else
    p.image = img
    p.img_w = iw
    p.img_h = ih
    if p.scaled_src ~= p.hd_image then
      p.scaled_image = nil
    end
  end

  local pinned = {}
  for _, idx in ipairs(vis) do
    pinned[idx] = true
  end
  self:enforce_canvas_lru(pinned)
  return true
end

function DocLensView:describe_progress_stage(stage)
  if stage == "queued" then
    return tr("Waiting in Office export queue...")
  elseif stage == "starting" then
    return tr("Launching Office engine...")
  elseif stage == "exporting_pdf" then
    return tr("Waiting for Office to export original PDF (first launch ~3-5s)...")
  elseif stage == "inspecting_pdf" then
    return tr("Inspecting PDF page layout...")
  elseif stage == "pdf_ready" or stage == "rendering_pages" then
    if (self.progress_total or 0) > 0 then
      return string.format("%s %d / %d", tr("Rendering page"), math.max(1, self.progress_page or 0), self.progress_total)
    end
    return tr("Rendering PDF pages...")
  end
  return self.is_pdf and tr("Rendering PDF pages...") or tr("Rendering Exact Layout via Office/PDF...")
end

function DocLensView:schedule_viewport_render(immediate)
  if self.mode ~= "exact" or self._exact_slice_only or not self.exact_ready or not self.exact_pdf_path then return end
  if immediate then
    self:dispatch_viewport_render()
  else
    self.viewport_render_due = system.get_time() + 0.04
    if core.request_update then core.request_update(0.04) else core.redraw = true end
  end
end

function DocLensView:schedule_neighbor_prefetch(vis_start, vis_end, lgen)
  if self.mode ~= "exact" or not self.exact_ready or not self.exact_pdf_path then return end
  if self.viewport_inflight or self.prefetch_inflight or self.hd_rerender_inflight then return end
  if #self.exact_pages == 0 then return end

  local candidates = {
    (vis_end or 1) + 1,
    (vis_end or 1) + 2,
    (vis_start or 1) - 1,
  }
  local to_prefetch = {}
  for _, idx in ipairs(candidates) do
    if idx >= 1 and idx <= #self.exact_pages then
      local p = self.exact_pages_map[idx]
      if p and not p.image and not p.png_path then
        to_prefetch[#to_prefetch + 1] = idx
        if #to_prefetch >= 2 then break end
      end
    end
  end
  if #to_prefetch == 0 then return end

  local cfg = self:get_config()
  local render_scale = tonumber(cfg.render_scale) or 1.5
  local pgen = self.viewport_render_gen
  local completed_sync = false
  self.prefetch_inflight = true

  local h = exact_backend.render_pages(self.exact_pdf_path, self.path, {
    pages = to_prefetch,
    scale = render_scale,
    include_markup = self.show_revisions == true,
    signature = self.signature,
    priority = "low",
    coalesce_key = tostring(self.view_id) .. ":prefetch",
    on_page = function(ev)
      if self.load_generation ~= lgen then return end
      self:attach_page_image(ev.page, ev.path, false)
    end,
  }, function(res)
    completed_sync = true
    if self.load_generation ~= lgen then return end
    self.active_prefetch_handle = nil
    self.prefetch_inflight = false
    if res and res.ok and self.viewport_render_gen == pgen then
      for _, item in ipairs(res.pages or {}) do
        if self.exact_pages_map[item.page] and not self.exact_pages_map[item.page].png_path then
          self.exact_pages_map[item.page].png_path = item.path
        end
      end
    end
  end)

  if not completed_sync and self.load_generation == lgen then
    self.active_prefetch_handle = h
  end
end

function DocLensView:dispatch_viewport_render()
  self.viewport_render_due = nil
  if self._exact_slice_only then return end -- The slice has its own page indices and raster request.
  if self.mode ~= "exact" or not self.exact_ready or not self.exact_pdf_path or #self.exact_pages == 0 then
    return
  end

  local vis, vstart, vend = self:get_visible_page_indices()
  if #vis == 0 then return end

  -- Phase A: restore LRU-evicted visible pages directly from disk PNGs
  local restored_any = false
  local missing_vis = {}
  local missing_map = {}
  for _, idx in ipairs(vis) do
    local p = self.exact_pages_map[idx]
    if p then
      if not p.image and p.png_path then
        if self:attach_page_image(idx, p.png_path, false) then
          restored_any = true
        else
          p.png_path = nil
        end
      end
      if not p.image and not p.png_path then
        missing_vis[#missing_vis + 1] = idx
        missing_map[idx] = true
      end
    end
  end
  if restored_any then
    core.redraw = true
  end

  local lgen = self.load_generation

  -- Phase B: prioritize visible pages missing from disk/RAM
  if #missing_vis > 0 then
    if self.active_prefetch_handle then
      pcall(self.active_prefetch_handle.cancel, self.active_prefetch_handle)
      self.active_prefetch_handle = nil
      self.prefetch_inflight = false
    end
    if self.viewport_inflight then
      local covers_all = true
      local prev_set = self.viewport_requested_set or {}
      for _, idx in ipairs(missing_vis) do
        if not prev_set[idx] then
          covers_all = false
          break
        end
      end
      if covers_all then
        return
      end
      if self.active_render_handle then
        pcall(self.active_render_handle.cancel, self.active_render_handle)
        self.active_render_handle = nil
      end
      self.viewport_inflight = false
    end

    local cfg = self:get_config()
    local render_scale = tonumber(cfg.render_scale) or 1.5
    local rgen = (self.viewport_render_gen or 0) + 1
    self.viewport_render_gen = rgen
    self.viewport_inflight = true
    self.viewport_requested_set = missing_map

    if self.bg_rendering then
      self.progress_total = #missing_vis
      self.progress_page = 0
    end

    local done_pages = 0
    local completed_sync = false
    local h = exact_backend.render_pages(self.exact_pdf_path, self.path, {
      pages = missing_vis,
      scale = render_scale,
      include_markup = self.show_revisions == true,
      signature = self.signature,
      priority = "high",
      coalesce_key = tostring(self.view_id) .. ":base",
      on_page = function(ev)
        if self.load_generation ~= lgen then return end
        done_pages = done_pages + 1
        self:attach_page_image(ev.page, ev.path, false)
        if self.bg_rendering then
          self.progress_page = done_pages
          self.progress_pct = common.clamp(common.round(100 * done_pages / math.max(1, #missing_vis)), 0, 100)
          self.loading_message = self:describe_progress_stage("rendering_pages")
        end
        core.redraw = true
      end,
    }, function(res, err)
      completed_sync = true
      if self.load_generation ~= lgen or self.viewport_render_gen ~= rgen then
        return
      end
      self.active_render_handle = nil
      self.viewport_inflight = false
      self.viewport_requested_set = nil
      self.bg_rendering = false
      self.progress_indeterminate = false
      self.progress_pct = 100
      self.display_progress = 100

      if res and res.ok then
        for _, item in ipairs(res.pages or {}) do
          local rec = self.exact_pages_map[item.page]
          if rec and not rec.image then
            self:attach_page_image(item.page, item.path, false)
          end
        end
        core.redraw = true
        self:schedule_viewport_render(false)
      elseif err and err ~= "cancelled" then
        core.warn("DocLens viewport render failed: %s", tostring(err))
      end
    end)

    if not completed_sync and self.load_generation == lgen and self.viewport_render_gen == rgen then
      self.active_render_handle = h
    end
    return
  end

  if self.bg_rendering then
    self.bg_rendering = false
    self.progress_indeterminate = false
    self.progress_pct = 100
    self.display_progress = 100
  end

  -- Phase C: visible pages are crisp; prefetch ±1..2 neighbors gently
  self:schedule_neighbor_prefetch(vstart, vend, lgen)
end

function DocLensView:show_exact_slice(meta, render_scale)
  self._exact_slice_only = meta
  self.exact_pdf_path = meta.pdf_path
  self.exact_backend_used, self.exact_cache_hit = meta.backend, false
  self:init_exact_placeholders(meta, render_scale)
  self.exact_ready, self.loading, self.bg_rendering = true, false, false
  self.progress_indeterminate = false
  self.pending_scroll_sync, self.pending_scroll_ratio = nil, nil

  local page = self.exact_pages[meta.target_page]
  local _, _, _, h = self:get_content_bounds()
  local offset = math.max(0, common.clamp(meta.target_y_ratio or 0, 0, 1) * page.target_h - h * .2)
  self.scroll.to.y = meta.target_page == 1 and offset or page.y_offset + offset
  self:clamp_scroll_position()
  self.scroll.y = self.scroll.to.y
  self:update_current_page()
  self:update_scrollbar()

  local local_page = meta.target_page - meta.slice_from + 1
  local gen = self.load_generation
  local finished = false
  local render = exact_backend.render_pages(meta.pdf_path, self.path, {
    pages = {local_page}, scale = render_scale, preview_slice = true, priority = "high",
    on_page = function(ev)
      if self.load_generation == gen and self._exact_slice_only == meta then
        self:attach_page_image(meta.slice_from + ev.page - 1, ev.path, false)
        core.redraw = true
      end
    end,
  }, function()
    finished = true
    if self.load_generation == gen and self._exact_slice_only == meta then self.active_render_handle = nil end
  end)
  if not finished then self.active_render_handle = render end
  core.redraw = true
end

function DocLensView:promote_exact_slice(meta, render_scale)
  local slice = self._exact_slice_only
  local pending = self.active_render_handle
  self.active_render_handle = nil
  if pending then pending:cancel() end
  local _, _, vw, vh = self:get_content_bounds()
  local function relative_position(x, y)
    local pivot = y + vh * .35
    local page = self.exact_pages[1]
    for _, p in ipairs(self.exact_pages) do
      if p.y_offset > pivot then break end
      page = p
    end
    return {index = page.index, x = (x + vw*.5 - page.x_offset) / page.target_w,
      y = (pivot - page.y_offset) / page.target_h}
  end
  local current = relative_position(self.scroll.x, self.scroll.y)
  local destination = relative_position(self.scroll.to.x, self.scroll.to.y)
  self.exact_pdf_path = meta.pdf_path
  self.exact_backend_used = meta.backend
  self._exact_slice_only = nil

  if #meta.page_sizes == #self.exact_pages and meta.backend == slice.backend
      and (meta.export_mode == "print_fast" or meta.export_mode == "print_markup") then
    -- These records may be on screen now. Keep decoded and scaled canvases;
    -- their temporary PNG paths must not survive past the source change.
    for i, p in ipairs(self.exact_pages) do
      local size = meta.page_sizes[i]
      p.png_path = nil
      p.pdf_w = math.max(100, tonumber(size.w) or 612)
      p.pdf_h = math.max(100, tonumber(size.h) or 792)
      p.orig_w = math.max(120, common.round(p.pdf_w * render_scale))
      p.orig_h = math.max(120, common.round(p.pdf_h * render_scale))
    end
    self:layout_exact_pages()
  else
    local cover = slice.provisional and self.exact_pages[1]
    local size = meta.page_sizes[1]
    local compatible = cover and cover.image and size and meta.backend == "word"
      and (meta.export_mode == "print_fast" or meta.export_mode == "print_markup") and tonumber(size.w) == cover.pdf_w and tonumber(size.h) == cover.pdf_h
    if not compatible then self:release_all_canvases() end
    self:init_exact_placeholders(meta, render_scale)
    if compatible then
      cover.png_path = nil
      self.exact_pages[1], self.exact_pages_map[1] = cover, cover
      self:layout_exact_pages()
      self:enforce_canvas_lru({[1]=true})
    end
  end
  local function restore(pos)
    local page = self.exact_pages[math.min(pos.index, #self.exact_pages)]
    return page.x_offset + pos.x*page.target_w - vw*.5, page.y_offset + pos.y*page.target_h - vh*.35
  end
  self.scroll.x, self.scroll.y = restore(current)
  self.scroll.to.x, self.scroll.to.y = restore(destination)
  self:clamp_scroll_position()
  self.scroll.x = common.clamp(self.scroll.x, 0, math.max(0, self.exact_content_w - vw))
  self.scroll.y = common.clamp(self.scroll.y, 0, math.max(0, self.exact_content_h - vh))
  self._last_vp_scroll_y, self._last_vp_scroll_to_y = self.scroll.y, self.scroll.to.y
  self:update_current_page()
  self:update_scrollbar()
  if self.exact_text then
    self.exact_text.path = self.exact_pdf_path
    self.exact_text.opts.signature = self:exact_text_signature()
    if self.exact_text.find.open then self.exact_text:reset_index() end
  end
  self:schedule_viewport_render(true)
  core.redraw = true
end

local function export_focus(sync)
  if not sync then return {home = true} end
  if not sync.focus_heading and (sync.exact_page or 1) == 1 and (sync.ratio or 0) == 0
      and (sync.exact_page_ratio or 0) <= 0 and (sync.exact_y or sync.reading_y or 0) <= 0
      and (sync.exact_x or sync.reading_x or 0) == 0 then
    return {home = true}
  end
  return {focus_heading = sync.focus_heading, focus_ratio = sync.ratio,
    focus_page = sync.exact_page, focus_y_ratio = sync.exact_page_ratio}
end

function DocLensView:load_exact_mode(force)
  self:close_exact_text()
  self:cancel_active_tasks()
  self:release_all_canvases()
  self._exact_slice_only = nil
  local gen = self.load_generation + 1
  self.load_generation = gen
  self.error_message = nil
  self.loading = true
  self.bg_rendering = true
  self.exact_ready = false
  self.exact_pages = {}
  self.exact_pages_map = {}
  self.canvas_resident_bytes = 0
  self.viewport_render_due = nil
  self.viewport_inflight = false
  self.prefetch_inflight = false
  self.viewport_requested_set = nil
  self.viewport_render_gen = (self.viewport_render_gen or 0) + 1
  self.hd_rerender_due = nil
  self.hd_rerender_inflight = false
  self.hd_rerender_gen = self.hd_rerender_gen + 1

  self.progress_pct = 0
  self.display_progress = 0
  self.progress_indeterminate = not self.is_pdf
  self.progress_stage = self.is_pdf and "inspecting_pdf" or "starting"
  self.progress_page = 0
  self.progress_total = 0
  self.progress_start_time = system.get_time()
  self.loading_message = self:describe_progress_stage(self.progress_stage)
  core.redraw = true

  local cfg = self:get_config()
  local render_scale = tonumber(cfg.render_scale) or 1.5

  local completed_sync, preview_shown = false, false
  local preview_sync
  local function show_pdf(meta)
    self.exact_backend_used = meta.backend
    self.exact_cache_hit = meta.cache_hit == true
    if meta.pdf_path then self.exact_pdf_path = meta.pdf_path end

    self:init_exact_placeholders(meta, render_scale)
    if #self.exact_pages == 0 then
      self.loading = false
      self.bg_rendering = false
      self.progress_indeterminate = false
      self.error_message = tr("No rendered pages could be loaded.")
      core.redraw = true
      return false
    end

    self.exact_ready = true
    self.loading = false
    if self.pending_scroll_sync then
      self:apply_scroll_sync(self.pending_scroll_sync)
    elseif self.pending_scroll_ratio then
      self:apply_scroll_ratio(self.pending_scroll_ratio)
    end
    self.progress_indeterminate = false
    self.progress_pct = 0
    self.display_progress = 0
    self.bg_rendering = true
    self._last_vp_scroll_y = self.scroll.y or 0
    self._last_vp_scroll_to_y = self.scroll.to.y or 0
    -- The next update can apply a saved offset using the final viewport size.
    if not self._restored_scroll_y then self:dispatch_viewport_render() end
    core.redraw = true
    return true
  end

  local h = exact_backend.prepare_pdf(self.path, {
    backend = cfg.exact_backend or "auto",
    force = force,
    include_markup = self.show_revisions == true,
    retain_word_runtime = function() return self:get_config().warm_word_runtime == true end,
    persist_home_preview_cache = cfg.persist_home_preview_cache == true,
    focus = not self._restored_scroll_y and export_focus(self.pending_scroll_sync) or nil,
    preview_scale = render_scale,
    on_progress = function(ev)
      if self.load_generation ~= gen then return end
      if ev.stage then self.progress_stage = ev.stage end
      if ev.indeterminate ~= nil then self.progress_indeterminate = ev.indeterminate end
      if ev.backend then self.exact_backend_used = ev.backend end
      if ev.pdf_path then self.exact_pdf_path = ev.pdf_path end
      if ev.page_count then self.progress_total = ev.page_count end
      self.loading_message = self:describe_progress_stage(self.progress_stage)
      core.redraw = true
    end,
    on_preview = function(meta)
      if self.load_generation ~= gen or self.mode ~= "exact" then return end
      if meta.slice_from then
        self:show_exact_slice(meta, render_scale)
        return
      elseif self._exact_slice_only then
        self:promote_exact_slice(meta, render_scale)
        preview_shown = true
        return
      end
      local pending = not self._restored_scroll_y and self.pending_scroll_sync
      preview_shown = show_pdf(meta)
      if preview_shown and pending and pending.from == "reading" and pending.reading_y then
        preview_sync = {state=pending, x=self.scroll.to.x, y=self.scroll.to.y,
          zoom=self.zoom_scale, mode=self.zoom_mode}
      end
    end,
  }, function(meta, err)
    completed_sync = true
    if self.load_generation ~= gen then return end
    self.active_export_handle = nil
    if preview_shown then
      -- Keep already-presented canvases and the user's viewport. If the
      -- provisional Reading->Exact scroll has not been changed, refine it.
      if meta then
        self.exact_anchors = type(meta.anchors) == "table" and meta.anchors or {}
        local p = preview_sync
        if #self.exact_anchors > 0 and p and self.mode == "exact" and not self._pan_button
            and not self:scrollbar_dragging() and self.scroll.to.x == p.x and self.scroll.to.y == p.y
            and self.zoom_scale == p.zoom and self.zoom_mode == p.mode then
          self:apply_scroll_sync(p.state)
          self:schedule_viewport_render(true)
        end
      else
        core.warn("DocLens: could not finalize Word preview metadata: %s", tostring(err))
      end
      core.redraw = true
    elseif meta then
      if self._exact_slice_only then
        self:promote_exact_slice(meta, render_scale)
        self.exact_anchors = meta.anchors or {}
      else
        show_pdf(meta)
      end
    else
      if self._exact_slice_only then
        self:close_exact_text()
        self:cancel_active_tasks()
        self:release_all_canvases()
        self._exact_slice_only, self.exact_pdf_path, self.exact_ready = nil, nil, false
      end
      self.loading = false
      self.bg_rendering = false
      self.progress_indeterminate = false
      self.error_message = err or tr("Exact Layout rendering failed.")
      core.redraw = true
    end
  end)

  if not completed_sync and self.load_generation == gen then
    self.active_export_handle = h
  end
  self:cancel_exact_preload()
end

local function is_office_lock_file(path)
  local base = common.basename(path or "")
  if type(base) ~= "string" or base:sub(1, 2) ~= "~$" then
    return false
  end
  return docx_parser.detect_format(path) == "unknown"
end

function DocLensView:get_load_state()
  if self.deferred_load then return "deferred" end
  if self._starting_load or self.loading then return "loading" end
  if self.error_message then return "failed" end
  if (self.mode == "reading" and self.reading_ready)
     or (self.mode == "exact" and self.exact_ready) then return "ready" end
  return "idle"
end

function DocLensView:start_current_mode(force)
  if self._disposed or self._starting_load then return end
  self.deferred_load = false
  self.error_message = nil
  self._starting_load = true
  local ok, err = pcall(self.load_current_mode, self, force)
  self._starting_load = false
  if not ok then
    -- Invalidate any partial load queued before the synchronous error.
    self.load_generation = self.load_generation + 1
    self:cancel_active_tasks()
    self.loading = false
    self.bg_rendering = false
    self.progress_indeterminate = false
    self.viewport_render_due = nil
    self.error_message = tr("Failed to load document.") .. " " .. tostring(err)
    core.redraw = true
  end
end

function DocLensView:ensure_loaded()
  if self:get_load_state() == "deferred" then self:start_current_mode(false) end
end

function DocLensView:load_current_mode(force)
  if is_office_lock_file(self.path) then
    self:cancel_active_tasks()
    self.loading = false
    self.bg_rendering = false
    self.progress_indeterminate = false
    local locale = package.loaded["plugins.locale_zh_cn"]
    if locale and locale.enabled then
      self.error_message = "这是 Microsoft Office 打开文档时生成的临时锁文件（~$ 开头），并非文档正文；请打开不带 ~$ 前缀的原文件。"
    else
      self.error_message = "This is a temporary Microsoft Office lock file (~$...), not a document. Please open the original file without the ~$ prefix."
    end
    core.redraw = true
    return
  end
  self.signature = file_signature(self.path)
  self.stat_signature = exact_backend.quick_stat_sig(self.path)
  if self.mode == "exact" then
    self:load_exact_mode(force)
  else
    self:load_reading_mode(force)
  end
end

function DocLensView:set_mode(target_mode)
  if self.is_pdf then return end
  if target_mode ~= "reading" and target_mode ~= "exact" then return end
  if self.mode == target_mode then
    if self.deferred_load then self:ensure_loaded() end
    return
  end

  local md_scroll = self.mode == "reading" and self.md_view and self.md_view.scroll
  if target_mode == "exact" and md_scroll and not self._restored_scroll_y
      and md_scroll.y == 0 and md_scroll.to.y == 0 and md_scroll.x == 0 and md_scroll.to.x == 0 then
    self.pending_scroll_sync, self.pending_scroll_ratio = nil, nil
  else
    self.pending_scroll_sync = self:capture_scroll_sync()
    self.pending_scroll_ratio = self.pending_scroll_sync.ratio
  end
  -- A pixel offset belongs to its original layout, not the newly selected mode.
  self._restored_scroll_y = nil
  self._exact_preload_idle_token = nil
  if target_mode == "reading" then
    self:close_exact_text()
    self:leave_fullscreen()
    if self._exact_slice_only or not self.exact_ready then
      self.load_generation = self.load_generation + 1
      self:cancel_active_tasks()
      self:release_all_canvases()
      self.exact_ready = false
      self._exact_slice_only = nil
    end
  end
  self.mode = target_mode
  if self.on_mode_changed then
    pcall(self.on_mode_changed, target_mode)
  end

  if target_mode == "reading" and self.reading_ready and self.md_view then
    self.error_message = nil
    self.loading = false
    self.bg_rendering = false
    self:sync_md_geometry()
    if self.md_view:is_ready() then
      self:apply_scroll_sync(self.pending_scroll_sync)
    end
  elseif target_mode == "exact" and self.exact_ready and #self.exact_pages > 0 then
    self.error_message = nil
    self.loading = false
    self:layout_exact_pages()
    self:apply_scroll_sync(self.pending_scroll_sync)
    self:schedule_viewport_render(true)
  else
    self:start_current_mode(false)
  end
  core.redraw = true
end

function DocLensView:toggle_mode()
  if self.is_pdf then return end
  self:set_mode(self.mode == "reading" and "exact" or "reading")
end

function DocLensView:toggle_revisions()
  if self.is_pdf or self.is_presentation then return end
  self:cancel_exact_preload()
  if self.mode == "reading" and self.reading_ready and self.md_view
     and not self._restored_scroll_y and not self.pending_scroll_sync then
    self.pending_scroll_sync = self:capture_scroll_sync()
    self.pending_scroll_ratio = self.pending_scroll_sync.ratio
  end
  self.show_revisions = not self.show_revisions
  if self.reading_ready and self.unzip_dir then
    local parsed = docx_parser.unpacked_to_markdown(self.unzip_dir, {
      show_revisions = self.show_revisions,
    })
    if parsed then
      self.parse_stats = parsed.stats
      self.outline = parsed.outline or {}
      self.reading_toc_titles = parsed.toc_titles
      self:attach_markdown(parsed.markdown, self.unzip_dir)
      if self.mode == "reading" and self.pending_scroll_sync and self.md_view and self.md_view:is_ready() then
        self:apply_scroll_sync(self.pending_scroll_sync)
      end
    end
  end
  if self.exact_ready then
    self.pending_scroll_sync = (self.mode == "exact") and self:capture_scroll_sync() or self.pending_scroll_sync
    self.pending_scroll_ratio = (self.mode == "exact") and self:get_scroll_ratio() or self.pending_scroll_ratio
    self:release_all_canvases()
    self.exact_ready = false
    self.exact_pages = {}
    self.exact_pages_map = {}
    if self.mode == "exact" then
      self:start_current_mode(false)
    end
  elseif self.mode == "exact" then
    self:start_current_mode(false)
  end
  core.redraw = true
end

function DocLensView:reload(force)
  self:cancel_exact_preload()
  if not self._restored_scroll_y and not self.pending_scroll_sync then
    local has_pos = (self.mode == "reading" and self.reading_ready and self.md_view)
      or (self.mode == "exact" and self.exact_ready and #self.exact_pages > 0)
    if has_pos then
      self.pending_scroll_sync = self:capture_scroll_sync()
      self.pending_scroll_ratio = self.pending_scroll_sync.ratio
    end
  end
  self:cancel_active_tasks()
  self:release_all_canvases()
  self.reading_ready = false
  self.exact_ready = false
  self.exact_pages = {}
  self.exact_pages_map = {}
  self:start_current_mode(force ~= false)
end

-- Fast geometry pass only; actual image:scaled(...) runs lazily for visible pages in draw_exact_pages()
function DocLensView:layout_exact_pages()
  if #self.exact_pages == 0 then
    self.exact_content_w = 0
    self.exact_content_h = 0
    return
  end

  local pad_x = style.padding.x * 1.5
  local pad_y = style.padding.y
  local gap_y = common.round(14 * SCALE)
  local _, _, viewport_w, viewport_h = self:get_content_bounds()
  local avail_w = math.max(1, (viewport_w > 0 and viewport_w or 900) - pad_x * 2)
  local avail_h = math.max(1, (viewport_h > 0 and viewport_h or 740) - pad_y * 2)

  local max_page_w = 0
  local cur_y = pad_y

  for _, p in ipairs(self.exact_pages) do
    local target_w
    if self.zoom_mode == "fit" then
      target_w = math.min(avail_w, common.round(980 * SCALE))
    else
      local base_display_w = math.min(p.orig_w, common.round(794 * SCALE))
      target_w = common.round(base_display_w * self.zoom_scale)
    end
    local ratio = p.orig_h / math.max(1, p.orig_w)
    target_w = math.min(target_w, 4800, 6400 / ratio)
    if self.is_presentation and self.zoom_mode == "fit" then
      target_w = math.min(target_w, avail_h / ratio)
    end
    target_w = math.max(1, math.floor(target_w))
    local target_h = math.max(1, common.round(target_w * ratio))

    if p.target_w ~= target_w or p.target_h ~= target_h then
      p.target_w = target_w
      p.target_h = target_h
      if p.scaled_w ~= target_w or p.scaled_h ~= target_h then
        p.scaled_image = nil
      end
    end

    p.y_offset = cur_y
    cur_y = cur_y + target_h + gap_y
    if target_w > max_page_w then max_page_w = target_w end
  end

  self.exact_content_w = math.ceil(max_page_w + pad_x * 2)
  self.exact_content_h = cur_y - gap_y + pad_y
  local content_w = math.max(viewport_w, self.exact_content_w)
  for _, p in ipairs(self.exact_pages) do
    p.x_offset = math.floor((content_w - p.target_w) / 2)
  end
  self:clamp_scroll_position()
  self.scroll.x = common.clamp(self.scroll.x, 0, math.max(0, self.exact_content_w - viewport_w))
  self.scroll.y = common.clamp(self.scroll.y, 0, math.max(0, self.exact_content_h - viewport_h))
end

-- Shared by canvas, zoom anchoring, text hit tests and overlays.
function DocLensView:exact_page_rect(p)
  local x, y = self:get_content_bounds()
  return x + (p.x_offset or 0) - self.scroll.x, y + p.y_offset - self.scroll.y,
    p.target_w, p.target_h
end

function DocLensView:exact_zoom_anchor()
  local bx, by, bw, bh = self:get_content_bounds()
  local cx, cy = bx + bw / 2, by + bh / 2
  local best, distance
  for _, p in ipairs(self.exact_pages) do
    local _, y, _, h = self:exact_page_rect(p)
    local d = math.max(y - cy, cy - y - h, 0)
    if not best or d < distance then best, distance = p, d end
    if d == 0 then break end
  end
  if best then
    local x, y, w, h = self:exact_page_rect(best)
    return {page = best, x = (cx - x) / w, y = (cy - y) / h}
  end
end

function DocLensView:restore_exact_zoom_anchor(anchor)
  if not anchor then return end
  local _, _, w, h = self:get_content_bounds()
  local p = anchor.page
  self.scroll.to.x = p.x_offset + anchor.x * p.target_w - w / 2
  self.scroll.to.y = p.y_offset + anchor.y * p.target_h - h / 2
  self:clamp_scroll_position()
  self.scroll.x, self.scroll.y = self.scroll.to.x, self.scroll.to.y
  self:update_scrollbar()
end

function DocLensView:ensure_page_scaled(p)
  if not p.image and p.png_path then
    self:attach_page_image(p.index, p.png_path, false)
  end
  if not p.image then
    return nil
  end
  local tw, th = p.target_w or p.orig_w, p.target_h or p.orig_h
  local base_w = (p.img_w and p.img_w > 0) and p.img_w or p.orig_w
  local base_h = (p.img_h and p.img_h > 0) and p.img_h or p.orig_h
  local use_hd = p.hd_image and (p.hd_w or 0) > base_w
  local src = use_hd and p.hd_image or p.image
  local src_w = use_hd and p.hd_w or base_w
  local src_h = use_hd and p.hd_h or base_h

  if not self._exact_slice_only and self.exact_pdf_path and not self.bg_rendering and tw > src_w * 1.15 and src_w < 3100 and not self.hd_rerender_inflight then
    self.hd_rerender_due = self.hd_rerender_due or (system.get_time() + 0.18)
  end

  if p.scaled_image and p.scaled_w == tw and p.scaled_h == th and p.scaled_src == src then
    return p.scaled_image
  end
  if tw == src_w and th == src_h then
    p.scaled_image = src
  else
    local ok_s, scaled = pcall(function() return src:scaled(tw, th, "linear") end)
    p.scaled_image = (ok_s and scaled) or src:scaled(tw, th, "nearest")
  end
  p.scaled_w = tw
  p.scaled_h = th
  p.scaled_src = src
  return p.scaled_image
end

function DocLensView:trigger_hd_rerender()
  self.hd_rerender_due = nil
  if self.mode ~= "exact" or self._exact_slice_only or not self.exact_pdf_path
      or self.bg_rendering or self.hd_rerender_inflight then
    return
  end
  local vis = self:get_visible_page_indices()
  local needed = {}
  local max_tw = 0
  for _, idx in ipairs(vis) do
    local p = self.exact_pages_map[idx]
    if p then
      local tw = p.target_w or p.orig_w
      local base_w = (p.img_w and p.img_w > 0) and p.img_w or p.orig_w
      local cur_w = (p.hd_image and p.hd_w) or base_w
      if tw > cur_w * 1.15 and cur_w < 3100 then
        needed[#needed + 1] = idx
        if tw > max_tw then max_tw = tw end
      end
    end
  end
  if #needed == 0 then return end

  local lgen = self.load_generation
  local rgen = self.hd_rerender_gen + 1
  self.hd_rerender_gen = rgen
  self.hd_rerender_inflight = true
  core.redraw = true

  local completed_sync = false
  local h = exact_backend.render_pages(self.exact_pdf_path, self.path, {
    pages = needed,
    target_width = math.min(3200, max_tw),
    include_markup = self.show_revisions == true,
    signature = self.signature,
    priority = "high",
    coalesce_key = tostring(self.view_id) .. ":hd",
  }, function(res)
    completed_sync = true
    self.active_hd_handle = nil
    if self.load_generation ~= lgen then return end
    if self.hd_rerender_gen ~= rgen then
      self.hd_rerender_inflight = false
      self.hd_rerender_due = system.get_time() + 0.05
      return
    end
    self.hd_rerender_inflight = false
    if res and res.ok then
      for _, item in ipairs(res.pages or {}) do
        if item.path then
          self:attach_page_image(item.page, item.path, true)
        end
      end
    end
    core.redraw = true
  end)

  if not completed_sync and self.load_generation == lgen and self.hd_rerender_gen == rgen then
    self.active_hd_handle = h
  end
end

function DocLensView:zoom_by(delta)
  if self.mode ~= "exact" then return end
  self._exact_text_idle_since = nil
  local anchor = self:exact_zoom_anchor()
  if self.zoom_mode == "fit" and self.exact_pages[1] then
    local p = self.exact_pages[1]
    local base_display_w = math.min(p.orig_w, common.round(794 * SCALE))
    self.zoom_scale = common.clamp((p.target_w or base_display_w) / math.max(1, base_display_w), 0.5, 3.0)
  end
  self.zoom_mode = "fixed"
  self.zoom_scale = common.clamp(common.round((self.zoom_scale + delta) * 100) / 100, 0.5, 3.0)
  self.hd_rerender_gen = self.hd_rerender_gen + 1
  self.hd_rerender_due = system.get_time() + 0.20
  self:layout_exact_pages()
  self:restore_exact_zoom_anchor(anchor)
  self:schedule_viewport_render(false)
  core.redraw = true
end

function DocLensView:zoom_in() self:zoom_by(0.15) end
function DocLensView:zoom_out() self:zoom_by(-0.15) end

function DocLensView:zoom_fit()
  if self.mode ~= "exact" then return end
  self._exact_text_idle_since = nil
  local anchor = self:exact_zoom_anchor()
  self.zoom_mode = "fit"
  self.zoom_scale = 1.0
  self.hd_rerender_gen = self.hd_rerender_gen + 1
  self.hd_rerender_due = nil
  for _, p in ipairs(self.exact_pages) do
    p.hd_image = nil
    p.hd_w = 0
    p.hd_h = 0
    p.scaled_image = nil
    p.scaled_src = nil
  end
  self:layout_exact_pages()
  self:restore_exact_zoom_anchor(anchor)
  self:enforce_canvas_lru()
  self:schedule_viewport_render(false)
  core.redraw = true
end

function DocLensView:scroll_to_page(page_idx)
  if self.mode ~= "exact" or #self.exact_pages == 0 then return end
  page_idx = common.clamp(page_idx, 1, #self.exact_pages)
  local p = self.exact_pages[page_idx]
  if p then
    local _, _, _, bh = self:get_content_bounds()
    local view_h = math.max(200, bh)
    local target_y = math.max(0, p.y_offset - style.padding.y / 2)
    if self.is_presentation and (p.target_h or 0) < view_h then
      target_y = math.max(0, p.y_offset - math.floor((view_h - (p.target_h or 0)) / 2))
    end
    self._restored_scroll_y = nil
    self.scroll.to.y = target_y
    if math.abs(target_y - (self.scroll.y or 0)) > view_h * 1.5 then
      self.scroll.y = target_y
    end
    if self.size.y > 0 then
      self:clamp_scroll_position()
    end
    self.current_page = page_idx
    self:schedule_viewport_render(true)
    core.redraw = true
  end
end

function DocLensView:next_page()
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    local y = self.md_view.scroll.to.y
    self.md_view.scroll.to.y = y + math.max(80, self.md_view.size.y * 0.85)
    self.md_view:clamp_scroll_position()
    self:note_scroll_input(self.md_view, y)
    core.redraw = true
    return
  end
  self:scroll_to_page((self.current_page or 1) + 1)
end

function DocLensView:prev_page()
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    local y = self.md_view.scroll.to.y
    self.md_view.scroll.to.y = y - math.max(80, self.md_view.size.y * 0.85)
    self.md_view:clamp_scroll_position()
    self:note_scroll_input(self.md_view, y)
    core.redraw = true
    return
  end
  self:scroll_to_page((self.current_page or 1) - 1)
end

function DocLensView:get_scrollable_size()
  if self.mode ~= "exact" then
    return 0
  end
  -- View's scrollbar gestures subtract the full View size, not the page viewport.
  local _, _, _, viewport_h = self:get_content_bounds()
  return (self.exact_content_h or 0) + self.size.y - viewport_h
end

function DocLensView:get_h_scrollable_size()
  if self.mode ~= "exact" then
    return 0
  end
  return self.exact_content_w or 0
end

function DocLensView:get_content_bounds()
  local th = self:toolbar_height() + self:exact_search_height()
  return self.position.x, self.position.y + th, self.size.x, math.max(0, self.size.y - th)
end

function DocLensView:is_fullscreen() return fullscreen.is_active(self) end
function DocLensView:toggle_fullscreen() return fullscreen.toggle(self) end
function DocLensView:leave_fullscreen() return fullscreen.leave(self) end

function DocLensView:on_fullscreen_geometry_changed()
  if self.mode == "exact" and self.exact_ready then
    self._last_exact_layout_w, self._last_exact_layout_h = self.size.x, self.size.y
    self:layout_exact_pages()
    self:update_scrollbar()
    self:update_current_page()
    self:schedule_viewport_render(false)
  end
end

function DocLensView:update_scrollbar()
  if self.mode ~= "exact" then return DocLensView.super.update_scrollbar(self) end
  local x, y, w, h = self:get_content_bounds()
  local function update(bar, extent, current, viewport)
    bar:set_size(x, y, w, h, extent)
    local limit = extent - viewport
    bar:set_percent(limit > 0 and current / limit or 0)
    bar:update()
  end
  update(self.v_scrollbar, self.exact_content_h or 0, self.scroll.y, h)
  update(self.h_scrollbar, self.exact_content_w or 0, self.scroll.x, w)
end

function DocLensView.open_in_system(path)
  if not path or path == "" then return false end
  if PLATFORM ~= "Linux" then return common.open_in_system(path) end
  -- The host's generic launcher uses shell formatting. Pass the path as one
  -- literal argument instead, including spaces, quotes and shell metacharacters.
  local opener = require("plugins.doclens.unix_tools").find_program("xdg-open")
  if not opener then
    core.error("Install xdg-utils (xdg-open) to open files outside Pragtical.")
    return false
  end
  local p, err = process.start({opener, system.absolute_path(path) or path}, {
    detach = true, stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_DISCARD,
    stderr = process.REDIRECT_DISCARD,
  })
  if not p then core.error("Could not start xdg-open: %s", tostring(err or "unknown error")) end
  return p ~= nil
end

function DocLensView.open_with_other_app(path)
  if not path or path == "" then return end
  if PLATFORM == "Windows" then
    local win_path = path:gsub("/", "\\")
    process.start({ "rundll32.exe", "shell32.dll,OpenAs_RunDLL", win_path }, {
      stdin = process.REDIRECT_DISCARD,
      stdout = process.REDIRECT_DISCARD,
      stderr = process.REDIRECT_DISCARD,
    })
  else
    return DocLensView.open_in_system(path)
  end
end

function DocLensView.reveal_in_folder(path)
  if not path or path == "" then return end
  if PLATFORM == "Windows" then
    local win_path = path:gsub("/", "\\")
    process.start({ "explorer.exe", "/select,", win_path }, {
      stdin = process.REDIRECT_DISCARD,
      stdout = process.REDIRECT_DISCARD,
      stderr = process.REDIRECT_DISCARD,
    })
  elseif PLATFORM == "Mac OS X" then
    process.start({ "open", "-R", path }, {
      stdin = process.REDIRECT_DISCARD,
      stdout = process.REDIRECT_DISCARD,
      stderr = process.REDIRECT_DISCARD,
    })
  else
    local dir = common.dirname(path) or path
    return DocLensView.open_in_system(dir)
  end
end

local function wrap_text_lines(font, text, max_w, max_lines)
  if not text or text == "" then return {} end
  local lines = {}
  local clean = tostring(text):gsub("\r\n", "\n"):gsub("\r", "\n")
  for raw_line in (clean .. "\n"):gmatch("(.-)\n") do
    if raw_line ~= "" then
      local cur = ""
      for uchar in raw_line:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        local cand = cur .. uchar
        if cur ~= "" and font:get_width(cand) > max_w then
          lines[#lines + 1] = cur
          cur = (uchar == " ") and "" or uchar
          if #lines >= max_lines then break end
        else
          cur = cand
        end
      end
      if #lines < max_lines and cur ~= "" then
        lines[#lines + 1] = cur
      end
      if #lines >= max_lines then break end
    end
  end
  return lines
end

local function draw_pill_buttons(buttons, hovered_id)
  for _, b in ipairs(buttons) do
    local hovered = (hovered_id == b.id) and not b.disabled
    local fill, border, text_color
    if b.active then
      fill = style.island_tab_active_bg or style.selection
      border = style.island_tab_active_bd or style.accent
      text_color = style.text
    elseif hovered then
      fill = style.line_highlight
      border = style.accent
      text_color = style.text
    else
      fill = style.background
      border = style.divider
      text_color = b.disabled and style.dim or style.text
    end
    draw_rounded_pill(b.x, b.y, b.w, b.h, common.round(6 * SCALE), fill, border)
    common.draw_text(style.font, text_color, b.label, "center", b.x, b.y, b.w, b.h)
  end
end

local EXACT_PRELOAD_IDLE = 1.25

function DocLensView:cancel_exact_preload()
  self._exact_preload_idle_token = nil
  self._exact_preload_attempt = nil
  for _, key in ipairs({"_exact_preload_handle", "_exact_preload_render_handle"}) do
    local handle = self[key]
    self[key] = nil
    if handle then handle:cancel() end
  end
end

function DocLensView:can_preload_exact()
  local cfg = self:get_config()
  return cfg.preload_exact_in_reading == true and cfg.enabled ~= false and not self._disposed
    and core.active_view == self and self.mode == "reading" and not self.deferred_load
    and not self.loading and not self.error_message and not self._restored_scroll_y
    and self.reading_ready and self.md_view and self.md_view:is_ready()
    and not self.is_pdf and self.kind ~= nil and self.signature
    and common.basename(self.path):sub(1, 2) ~= "~$"
end

function DocLensView:preload_exact_tiles(meta, token)
  -- A hot switch should not have to wait for WinRT startup or the first
  -- raster. Prime at most two ordinary cache tiles, at worker low priority.
  if not self:can_preload_exact() or self._exact_preload_attempt ~= token then return end
  local sync = self:capture_scroll_sync()
  local page = common.clamp(math.floor(1.5 + sync.ratio * (meta.page_count - 1)), 1, meta.page_count)
  if sync.focus_heading then
    local title = normalize_anchor_text(sync.focus_heading)
    for _, anchor in ipairs(meta.anchors or {}) do
      if normalize_anchor_text(anchor.text) == title then page = anchor.page; break end
    end
  end
  local pages = {page}
  if meta.page_count > 1 then pages[2] = page < meta.page_count and page + 1 or page - 1 end
  local done = false
  local h = exact_backend.render_pages(meta.pdf_path, self.path, {
    pages = pages, priority = "low", quiet = true, signature = self.signature,
    scale = tonumber(self:get_config().render_scale) or 1.5,
    include_markup = meta.include_markup,
  }, function()
    done = true
    if self._exact_preload_attempt == token then
      self._exact_preload_render_handle = nil
      self._exact_preload_handle = nil
    end
  end)
  if not done then self._exact_preload_render_handle = h end
  return not done
end

function DocLensView:schedule_exact_preload()
  if self._exact_preload_idle_token or self._exact_preload_attempt or not self:can_preload_exact() then return end
  local token = {}
  self._exact_preload_idle_token = token
  core.add_thread(function()
    local stable_since = system.get_time()
    local x, y, tx, ty
    -- Check focus even when Pragtical has stopped updating this tab.
    while self._exact_preload_idle_token == token and self:can_preload_exact() do
      local s = self.md_view.scroll
      local now = system.get_time()
      if x ~= s.x or y ~= s.y or tx ~= s.to.x or ty ~= s.to.y
          or math.abs(s.x - s.to.x) > .5 or math.abs(s.y - s.to.y) > .5 then
        x, y, tx, ty, stable_since = s.x, s.y, s.to.x, s.to.y, now
      elseif now - stable_since >= EXACT_PRELOAD_IDLE then
        self._exact_preload_attempt = token
        local h, err = exact_backend.preload_pdf(self.path, {
          backend = self:get_config().exact_backend or "auto",
          word_runtime = self:get_config().warm_word_runtime == true,
          include_markup = self.show_revisions == true,
          signature = self.signature,
        }, function(meta)
          if self._exact_preload_attempt ~= token then return end
          if not meta or not self:preload_exact_tiles(meta, token) then self._exact_preload_handle = nil end
        end)
        if err ~= "busy" then
          self._exact_preload_handle = h
          break
        end
        -- Do not queue an Office job while another document owns the slot.
        self._exact_preload_attempt = nil
        stable_since = now - EXACT_PRELOAD_IDLE + .25
      end
      coroutine.yield(.08)
    end
    if self._exact_preload_idle_token == token then self._exact_preload_idle_token = nil end
  end)
end

function DocLensView:update()
  DocLensView.super.update(self)
  local drawn = self._exact_slice_drawn
  self._exact_slice_drawn = nil
  if drawn and drawn == self._exact_slice_only and drawn.drawn then
    drawn.drawn()
    drawn.drawn = nil
  end
  if self.deferred_load then
    self:ensure_loaded()
  end

  local is_active = (core.active_view == self)
  local just_activated = is_active and not self._was_active_view
  self._was_active_view = is_active

  -- Honest two-stage progress animation (smooth marquee when indeterminate; true % when deterministic)
  if self.loading or self.bg_rendering then
    if not self.progress_indeterminate then
      local target = self.progress_pct or 0
      local prev = self.display_progress or 0
      local next_val = prev + (target - prev) * 0.25
      if math.abs(target - next_val) < 0.2 then next_val = target end
      self.display_progress = common.clamp(next_val, 0, 100)
    end
    core.redraw = true
  end

  if self.mode == "exact" and self.hd_rerender_due and system.get_time() >= self.hd_rerender_due then
    self:trigger_hd_rerender()
  end

  local cfg = self:get_config()
  if cfg.auto_reload and self.path and not self.deferred_load then
    local now = system.get_time()
    if now - (self.last_watch_check or 0) >= 1.5 then
      self.last_watch_check = now
      local cur_stat = exact_backend.quick_stat_sig(self.path)
      if cur_stat and cur_stat ~= self.stat_signature then
        self.stat_signature = cur_stat
        local cur_sig = file_signature(self.path)
        if cur_sig and self.signature and cur_sig ~= self.signature and not self.loading and not self.bg_rendering then
          self.signature = cur_sig
          self:reload(true)
        end
      end
    end
  end

  if cfg.preload_exact_in_reading ~= true and self.mode == "reading" and self._exact_preload_attempt then
    self:cancel_exact_preload()
  end
  if cfg.warm_word_runtime ~= true then self._word_warm_gen = nil end
  if is_active and self.mode == "reading" and not self.deferred_load and not self.error_message
      and cfg.enabled ~= false and cfg.warm_word_runtime == true and is_word_tab(self) then
    local gen = self.load_generation
    if self._word_warm_gen ~= gen and self._word_warm_pending ~= gen then
      self._word_warm_pending = gen
      core.add_thread(function()
        if self._word_warm_pending == gen then self._word_warm_pending = nil end
        if self._disposed or self.load_generation ~= gen or self.mode ~= "reading" or core.active_view ~= self then return end
        local current = self:get_config()
        if current.warm_word_runtime ~= true or current.enabled == false then return end
        local _, reason = exact_backend.warm_word_runtime(self.path, current.exact_backend or "auto")
        if reason ~= "busy" then self._word_warm_gen = gen end
      end)
    end
  end

  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    self.md_view:update()
    if self.md_view:is_ready() then
      self:apply_restored_scroll()
      if self.pending_scroll_sync then
        self:apply_scroll_sync(self.pending_scroll_sync)
      elseif self.pending_scroll_ratio then
        self:apply_scroll_ratio(self.pending_scroll_ratio)
      end
      if is_active and self._reading_drawn_gen == self.load_generation then
        self:schedule_exact_preload()
      end
    end
  elseif self.mode == "exact" and self.exact_ready and #self.exact_pages > 0 then
    local prev_w = self._last_exact_layout_w
    local prev_h = self._last_exact_layout_h
    if prev_w ~= self.size.x or (self.is_presentation and prev_h ~= self.size.y) then
      self._last_exact_layout_w = self.size.x
      self._last_exact_layout_h = self.size.y
      self:layout_exact_pages()
      self:update_scrollbar()
    end
    local restored = self:apply_restored_scroll()
    if self._restored_scroll_y then return end -- viewport has not been laid out yet
    self:update_current_page()
    if just_activated then
      self._exact_text_idle_since = nil
      local vis = self:get_visible_page_indices()
      local pinned, need_restore = {}, false
      for _, idx in ipairs(vis) do
        pinned[idx] = true
        local p = self.exact_pages_map[idx]
        if p and not p.image then need_restore = true end
      end
      DocLensView.enforce_global_canvas_lru(self, pinned)
      if need_restore and not restored then
        self:schedule_viewport_render(true)
      end
    end
    local sy = self.scroll.y or 0
    local sty = self.scroll.to.y or 0
    if restored then
      self._last_vp_scroll_y, self._last_vp_scroll_to_y = sy, sty
      self:schedule_viewport_render(true)
    elseif math.abs(sy - (self._last_vp_scroll_y or 0)) > 20 * SCALE
       or math.abs(sty - (self._last_vp_scroll_to_y or 0)) > 20 * SCALE
    then
      self._last_vp_scroll_y = sy
      self._last_vp_scroll_to_y = sty
      self:schedule_viewport_render(false)
    end
    if self.viewport_render_due then
      local delay = self.viewport_render_due - system.get_time()
      if delay <= 0 then
        self:dispatch_viewport_render()
      elseif core.request_update then
        core.request_update(delay)
      else
        core.redraw = true
      end
    end
    if is_active then self:update_exact_text() end
  end
end

function DocLensView:build_toolbar_buttons()
  local buttons = {}
  local font = style.font
  local pad_x = common.round(10 * SCALE)
  local btn_h = common.round(24 * SCALE)
  local gap = common.round(6 * SCALE)
  local y = self.position.y + math.floor((self:toolbar_height() - btn_h) / 2)
  local x = self.position.x + style.padding.x

  local function add_btn(id, label, active, disabled, action)
    local tw = font:get_width(label)
    local w = tw + pad_x * 2
    buttons[#buttons + 1] = {
      id = id,
      label = label,
      active = active,
      disabled = disabled,
      x = x,
      y = y,
      w = w,
      h = btn_h,
      action = action,
    }
    x = x + w + gap
  end

  if self.mode == "exact" then
    local full = self:is_fullscreen()
    add_btn("fullscreen", full and tr("Exit Fullscreen") or tr("Fullscreen"), full, not self.exact_ready, function()
      self:toggle_fullscreen()
    end)
    if self:get_config().exact_text_layer ~= false then
      add_btn("pan", self.exact_hand and tr("Pan") or tr("Select Text"), self.exact_hand, not self.exact_ready, function()
        self.exact_hand = not self.exact_hand
        core.redraw = true
      end)
    end
  end
  if not self.is_pdf then
    add_btn("reading", tr("Reading Mode"), self.mode == "reading", false, function()
      self:set_mode("reading")
    end)
    add_btn("exact", tr("Exact Layout"), self.mode == "exact", false, function()
      self:set_mode("exact")
    end)
    if not self.is_presentation then
      add_btn("revisions", tr("Revisions"), self.show_revisions, false, function()
        self:toggle_revisions()
      end)
    end
  else
    add_btn("pdf_badge", tr("PDF Layout"), true, true, nil)
  end

  if self.mode == "exact" then
    add_btn("zoom_fit", tr("Fit Width"), self.zoom_mode == "fit", not self.exact_ready, function()
      self:zoom_fit()
    end)
    add_btn("zoom_out", "-", false, not self.exact_ready, function()
      self:zoom_out()
    end)
    add_btn("zoom_in", "+", false, not self.exact_ready, function()
      self:zoom_in()
    end)
  end

  local reload_lbl = tr("Refresh")
  local rw = font:get_width(reload_lbl) + pad_x * 2
  local rx = self.position.x + self.size.x - style.padding.x - rw
  if rx > x + gap then
    buttons[#buttons + 1] = {
      id = "reload",
      label = reload_lbl,
      active = false,
      disabled = false,
      x = rx,
      y = y,
      w = rw,
      h = btn_h,
      action = function() self:reload(true) end,
    }
  end

  self.toolbar_buttons = buttons
  self.toolbar_right_used = x
end

function DocLensView:draw_toolbar()
  local th = self:toolbar_height()
  local px, py, pw = self.position.x, self.position.y, self.size.x
  renderer.draw_rect(px, py, pw, th, style.background2)
  renderer.draw_rect(px, py + th - 1, pw, 1, style.divider)

  self:build_toolbar_buttons()
  draw_pill_buttons(self.toolbar_buttons, self.hovered_btn_id)

  local info_text
  if self._exact_slice_only then
    info_text = tr("Exporting full document…")
  elseif self.bg_rendering and self.exact_ready then
    local tot = (self.progress_total or 0) > 0 and self.progress_total or #self.exact_pages
    info_text = string.format("%d / %d  (%s %d%%)", self.current_page or 1, tot, tr("Rendering page"), common.round(self.display_progress or 0))
  elseif self.mode == "exact" and self.exact_ready and #self.exact_pages > 0 then
    local zoom_pct = (self.zoom_mode == "fit") and tr("Fit") or string.format("%d%%", common.round(self.zoom_scale * 100))
    info_text = string.format("%d / %d  (%s)", self.current_page or 1, #self.exact_pages, zoom_pct)
    if self.is_presentation then
      info_text = info_text .. " · " .. tr("Static Slide")
    end
    if self.hd_rerender_inflight then
      info_text = info_text .. " · " .. tr("HD")
    end
  end

  if info_text then
    local iw = style.font:get_width(info_text)
    local ix = (self.toolbar_right_used or px) + common.round(8 * SCALE)
    local max_right = self.position.x + self.size.x - common.round(120 * SCALE)
    if ix + iw < max_right then
      common.draw_text(style.font, style.dim, info_text, "left", ix, py, iw + 10, th)
    end
  end

  if self:exact_search_height() > 0 then
    self.exact_text:draw_search(px, py + th, pw, self:exact_search_height())
  end

  -- Thin real-time streaming bar under toolbar while remaining pages continue loading
  if self.bg_rendering and self.exact_ready then
    local bar_h = math.max(2, common.round(3 * SCALE))
    local fill_w = math.floor(pw * common.clamp((self.display_progress or 0) / 100, 0, 1))
    renderer.draw_rect(px, py + th - bar_h, pw, bar_h, style.line_highlight)
    if fill_w > 0 then
      renderer.draw_rect(px, py + th - bar_h, fill_w, bar_h, style.accent)
    end
  end
end

function DocLensView:draw_progress_card()
  local bx, by, bw, bh = self:get_content_bounds()
  local card_w = math.min(common.round(520 * SCALE), math.max(240, bw - style.padding.x * 4))
  local card_h = common.round(166 * SCALE)
  local cx = bx + math.floor((bw - card_w) / 2)
  local cy = by + math.floor((bh - card_h) / 2)
  draw_rounded_pill(cx, cy, card_w, card_h, common.round(10 * SCALE), style.background2, style.divider)

  local pad = common.round(24 * SCALE)
  local inner_w = card_w - pad * 2
  local pct = common.clamp(common.round(self.display_progress or 0), 0, 100)
  local elapsed = math.max(0, system.get_time() - (self.progress_start_time or system.get_time()))
  local fname = self.path and (self.path:match("([^/\\]+)$") or "") or ""

  local title = self.loading_message or tr("Loading...")
  local right_badge = self.progress_indeterminate and string.format("%.1fs", elapsed) or string.format("%d%%", pct)
  common.draw_text(style.font, style.text, title, "left", cx + pad, cy + pad, inner_w - common.round(64 * SCALE), style.font:get_height())
  common.draw_text(style.font, style.accent, right_badge, "right", cx + pad, cy + pad, inner_w, style.font:get_height())

  local sub = self.progress_indeterminate and fname or string.format("%s  ·  %.1fs", fname, elapsed)
  common.draw_text(style.font, style.dim, sub, "left", cx + pad, cy + pad + common.round(26 * SCALE), inner_w, style.font:get_height())

  -- Honest two-stage track: sliding marquee while indeterminate; exact % fill once rendering pages
  local bar_y = cy + pad + common.round(58 * SCALE)
  local bar_h = common.round(10 * SCALE)
  local bar_r = common.round(5 * SCALE)
  draw_rounded_pill(cx + pad, bar_y, inner_w, bar_h, bar_r, style.background, style.divider)
  if self.progress_indeterminate then
    local seg_w = math.max(common.round(48 * SCALE), math.floor(inner_w * 0.32))
    local travel = math.max(0, inner_w - seg_w)
    local t = (1 - math.cos(elapsed * 2.8)) * 0.5
    draw_rounded_pill(cx + pad + math.floor(travel * t), bar_y, seg_w, bar_h, bar_r, style.accent, nil)
  else
    local fill_w = math.floor(inner_w * pct / 100)
    if fill_w > 4 then
      draw_rounded_pill(cx + pad, bar_y, fill_w, bar_h, bar_r, style.accent, nil)
    end
  end

  if not self.is_pdf then
    local tip = tr("Tip: Switch to Reading Mode anytime for instant text viewing.")
    common.draw_text(style.font, style.dim, tip, "left", cx + pad, bar_y + common.round(26 * SCALE), inner_w, style.font:get_height())
  end
end

function DocLensView:draw_error_card(title, detail)
  local bx, by, bw, bh = self:get_content_bounds()
  local card_w = math.min(common.round(580 * SCALE), math.max(260, bw - style.padding.x * 4))
  local font = style.font
  local lh = font:get_height()
  local pad_x = common.round(20 * SCALE)
  local pad_y = common.round(20 * SCALE)
  local lines = wrap_text_lines(font, detail, card_w - pad_x * 2, 3)

  local btn_h = common.round(26 * SCALE)
  local btn_pad = common.round(12 * SCALE)
  local btn_gap = common.round(8 * SCALE)
  local specs = {
    { id = "err_open_with", label = tr("Open With..."), action = function() DocLensView.open_with_other_app(self.path) end },
    { id = "err_reveal", label = tr("Show in Folder"), action = function() DocLensView.reveal_in_folder(self.path) end },
  }
  if not self.is_pdf and self.mode == "exact" then
    specs[#specs + 1] = { id = "err_reading", label = tr("Reading Mode"), action = function() self:set_mode("reading") end }
  end
  specs[#specs + 1] = { id = "err_retry", label = tr("Retry"), action = function() self:reload(true) end }

  local detail_h = (#lines > 0) and (#lines * lh + common.round(12 * SCALE)) or 0
  local card_h = pad_y * 2 + lh + common.round(10 * SCALE) + detail_h + btn_h + common.round(6 * SCALE)
  local cx = bx + math.floor((bw - card_w) / 2)
  local cy = by + math.floor((bh - card_h) / 2)

  draw_rounded_pill(cx, cy, card_w, card_h, common.round(10 * SCALE), style.background2, style.error)
  local ty = cy + pad_y
  common.draw_text(font, style.error, title, "center", cx + pad_x, ty, card_w - pad_x * 2, lh)
  ty = ty + lh + common.round(10 * SCALE)

  for _, ln in ipairs(lines) do
    common.draw_text(font, style.text, ln, "center", cx + pad_x, ty, card_w - pad_x * 2, lh)
    ty = ty + lh
  end

  local total_bw = 0
  for i, sp in ipairs(specs) do
    sp.w = font:get_width(sp.label) + btn_pad * 2
    total_bw = total_bw + sp.w + ((i > 1) and btn_gap or 0)
  end
  local btn_y = cy + card_h - pad_y - btn_h
  local cur_x = cx + math.max(pad_x, math.floor((card_w - total_bw) / 2))
  local buttons = {}
  for _, sp in ipairs(specs) do
    if cur_x + sp.w <= cx + card_w - pad_x then
      buttons[#buttons + 1] = {
        id = sp.id,
        label = sp.label,
        active = false,
        disabled = false,
        x = cur_x,
        y = btn_y,
        w = sp.w,
        h = btn_h,
        action = sp.action,
      }
      cur_x = cur_x + sp.w + btn_gap
    end
  end
  self.error_buttons = buttons
  draw_pill_buttons(buttons, self.hovered_err_btn_id)
end

function DocLensView:draw_exact_pages()
  local bx, by, bw, bh = self:get_content_bounds()
  core.push_clip_rect(bx, by, bw, bh)
  local visible_drawn, visible_missing = false, false

  for _, p in ipairs(self.exact_pages) do
    local tw = p.target_w or p.orig_w
    local th = p.target_h or p.orig_h
    local p_top = p.y_offset
    local p_bot = p_top + th
    if p_bot >= self.scroll.y - 120 and p_top <= self.scroll.y + bh + 120 then
      local scaled = self:ensure_page_scaled(p)
      local draw_x, draw_y = self:exact_page_rect(p)
      local on_screen = bw > 0 and bh > 0 and draw_y < by+bh and draw_y+th > by
        and draw_x < bx+bw and draw_x+tw > bx
      if on_screen then
        if scaled then visible_drawn = true else visible_missing = true end
      end
      renderer.draw_rect(draw_x - 1, draw_y - 1, tw + 2, th + 2, style.divider)
      renderer.draw_rect(draw_x, draw_y, tw, th, { 255, 255, 255, 255 })
      if scaled then
        self:touch_page_lru(p)
        renderer.draw_canvas(scaled, draw_x, draw_y)
        local slice = self._exact_slice_only
        if on_screen and slice and slice.drawn and p.index == slice.target_page then
          self._exact_slice_drawn = slice
          if core.request_update then core.request_update(0) end
        end
        if self.exact_text then self.exact_text:draw_page(p.index, draw_x, draw_y, tw, th) end
      else
        local ph = string.format("%s %d / %d", tr("Rendering page"), p.index, #self.exact_pages)
        common.draw_text(style.font, { 120, 126, 136, 255 }, ph, "center", draw_x, draw_y, tw, th)
      end
    end
  end

  -- Every actually visible canvas (excluding overscan) has been submitted.
  -- The worker is scheduled from a later update, never from this draw call.
  local was_drawn = self._exact_text_viewport_drawn
  self._exact_text_viewport_drawn = visible_drawn and not visible_missing
  self._exact_text_presented = self._exact_text_presented or self._exact_text_viewport_drawn
    or (self._exact_slice_only and visible_drawn)
  if not was_drawn and self._exact_text_viewport_drawn and core.request_update then
    core.request_update(0)
  end
  if visible_missing and not self.viewport_inflight and self.viewport_render_due == nil then
    self:schedule_viewport_render(false)
  end

  core.pop_clip_rect()
  self:draw_scrollbar()
end

function DocLensView:draw()
  if self.deferred_load then
    self:ensure_loaded()
  end
  self:draw_background(style.background)
  self.error_buttons = {}

  local bx, by, bw, bh = self:get_content_bounds()
  if self.error_message then
    self:draw_error_card(tr("Unable to Display Document"), self.error_message)
  elseif self.loading then
    self:draw_progress_card()
  elseif self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    core.push_clip_rect(bx, by, bw, bh)
    self.md_view:draw()
    core.pop_clip_rect()
    if bw > 0 and bh > 0 and core.active_view == self and self.reading_ready and self.md_view:is_ready()
        and self._reading_drawn_gen ~= self.load_generation then
      self._reading_drawn_gen = self.load_generation
      if core.request_update then core.request_update(0) end
    end
  elseif self.mode == "exact" and self.exact_ready then
    self:draw_exact_pages()
  end

  self:draw_toolbar()
end

function DocLensView:hit_toolbar_button(x, y)
  if y < self.position.y or y >= self.position.y + self:toolbar_height() then
    return nil
  end
  for _, b in ipairs(self.toolbar_buttons) do
    if not b.disabled and x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h then
      return b
    end
  end
  return nil
end

function DocLensView:hit_error_button(x, y)
  if not self.error_message then return nil end
  for _, b in ipairs(self.error_buttons or {}) do
    if not b.disabled and x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h then
      return b
    end
  end
  return nil
end

function DocLensView:on_mouse_pressed(button, x, y, clicks)
  local btn = (button == "left") and self:hit_toolbar_button(x, y)
  if btn and btn.action then
    btn.action()
    return true
  end
  local ebtn = (button == "left") and self:hit_error_button(x, y)
  if ebtn and ebtn.action then
    ebtn.action()
    return true
  end
  if y < self.position.y + self:toolbar_height() + self:exact_search_height() then
    return true
  end
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    local y_before = self.md_view.scroll.to.y
    local handled = self.md_view:on_mouse_pressed(button, x, y, clicks)
    self:note_scroll_input(self.md_view, y_before)
    return handled
  end
  local y_before = self.scroll.to.y
  local handled = DocLensView.super.on_mouse_pressed(self, button, x, y, clicks)
  self:note_scroll_input(self, y_before)
  if handled then return handled end
  local bx, by, bw, bh = self:get_content_bounds()
  if self.mode == "exact" and self.exact_ready and (button == "left" or button == "middle")
      and x >= bx and x < bx+bw and y >= by and y < by+bh then
    if button == "left" and not self._pan_space and not DocLensView.space_down and not self.exact_hand then
      local text = self.exact_text
      if not text then
        for _, p in ipairs(self.exact_pages) do
          local px, py, pw, ph = self:exact_page_rect(p)
          if x >= px and x < px+pw and y >= py and y < py+ph then
            text = self:ensure_exact_text()
            break
          end
        end
      end
      if text and text:press(x, y, clicks) then
        self.cursor = "ibeam"
        return true
      end
    end
    self._exact_text_idle_since = nil
    self._pan_button = button
    self.scroll.to.x, self.scroll.to.y = self.scroll.x, self.scroll.y
    self:note_scroll_input(self, y_before, true)
    self.cursor = "hand"
    return true
  end
end

function DocLensView:on_mouse_released(button, x, y)
  if button == self._pan_button then
    self._pan_button = nil
    self:schedule_viewport_render(false)
    return true
  end
  if button == "left" and self.exact_text and self.exact_text:release() then return true end
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    return self.md_view:on_mouse_released(button, x, y)
  end
  return DocLensView.super.on_mouse_released(self, button, x, y)
end

function DocLensView:on_mouse_moved(x, y, dx, dy)
  if self._pan_button then
    local prev_y = self.scroll.to.y
    self.scroll.to.x = self.scroll.x - dx
    self.scroll.to.y = self.scroll.y - dy
    self:clamp_scroll_position()
    self.scroll.x, self.scroll.y = self.scroll.to.x, self.scroll.to.y
    self:note_scroll_input(self, prev_y, true)
    self:update_scrollbar()
    self:schedule_viewport_render(false)
    self.cursor, core.redraw = "hand", true
    return true
  end
  if self.exact_text and self.exact_text:drag(x, y) then return true end
  if self.v_scrollbar.dragging or self.h_scrollbar.dragging then
    local prev_y = self.scroll.to.y
    local handled = DocLensView.super.on_mouse_moved(self, x, y, dx, dy)
    self:note_scroll_input(self, prev_y, true)
    self:schedule_viewport_render(false)
    return handled
  end
  local btn = self:hit_toolbar_button(x, y)
  local new_hov = btn and btn.id or nil
  if new_hov ~= self.hovered_btn_id then
    self.hovered_btn_id = new_hov
    core.redraw = true
  end
  local ebtn = self:hit_error_button(x, y)
  local new_ehov = ebtn and ebtn.id or nil
  if new_ehov ~= self.hovered_err_btn_id then
    self.hovered_err_btn_id = new_ehov
    core.redraw = true
  end
  if y < self.position.y + self:toolbar_height() + self:exact_search_height()
     and not (self.md_view and self.md_view.selecting) then
    self.cursor = new_hov and "hand" or (self:exact_search_height() > 0
      and y >= self.position.y + self:toolbar_height() and "ibeam" or "arrow")
    return true
  end
  if self.error_message then
    self.cursor = new_ehov and "hand" or "arrow"
    return DocLensView.super.on_mouse_moved(self, x, y, dx, dy)
  end
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    local y_before = self.md_view.scroll.to.y
    local res = self.md_view:on_mouse_moved(x, y, dx, dy)
    self:note_scroll_input(self.md_view, y_before)
    self.cursor = self.md_view.cursor or "ibeam"
    return res
  end
  self.cursor = "arrow"
  local y_before = self.scroll.to.y
  local res = DocLensView.super.on_mouse_moved(self, x, y, dx, dy)
  self:note_scroll_input(self, y_before)
  if not res and self.mode == "exact" and self.exact_ready then
    local is_text = not self._pan_space and not DocLensView.space_down and not self.exact_hand and self.exact_text
      and self.exact_text:hit(x, y, true)
    self.cursor = is_text and "ibeam" or "hand"
  end
  return res
end

function DocLensView:on_mouse_left()
  if self.hovered_btn_id then
    self.hovered_btn_id = nil
    core.redraw = true
  end
  if self.hovered_err_btn_id then
    self.hovered_err_btn_id = nil
    core.redraw = true
  end
  if self.md_view then
    self.md_view:on_mouse_left()
  end
  DocLensView.super.on_mouse_left(self)
end

function DocLensView:on_mouse_capture_lost()
  self._pan_button, self._pan_space = nil, nil
  if self.exact_text then self.exact_text:release() end
  if self.md_view then
    self.md_view:on_mouse_capture_lost()
  end
  DocLensView.super.on_mouse_capture_lost(self)
end

function DocLensView:on_mouse_wheel(y, x)
  local step = config.mouse_wheel_scroll or (70 * SCALE)
  local dx, dy = x or 0, y or 0
  if keymap.modkeys["shift"] and dx == 0 then
    dx, dy = dy, 0
  end

  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    local y_before = self.md_view.scroll.to.y
    if dx ~= 0 then
      self.md_view.scroll.to.x = self.md_view.scroll.to.x - dx * step
    end
    if dy ~= 0 then
      self.md_view.scroll.to.y = self.md_view.scroll.to.y - dy * step
    end
    self.md_view:clamp_scroll_position()
    if dy ~= 0 then self:note_scroll_input(self.md_view, y_before) end
    core.redraw = true
    return true
  end

  if self.mode == "exact" then
    self._exact_text_idle_since = nil
    if keymap.modkeys["ctrl"] then
      if dy > 0 then
        self:zoom_in()
      elseif dy < 0 then
        self:zoom_out()
      end
      return true
    end
    local y_before = self.scroll.to.y
    if dx ~= 0 then
      self.scroll.to.x = self.scroll.to.x - dx * step
    end
    if dy ~= 0 then
      self.scroll.to.y = self.scroll.to.y - dy * step
    end
    self:clamp_scroll_position()
    if dy ~= 0 then self:note_scroll_input(self, y_before) end
    self:schedule_viewport_render(false)
    core.redraw = true
    return true
  end

  return DocLensView.super.on_mouse_wheel(self, y, x)
end

function DocLensView:has_selection()
  if self.mode == "exact" then
    return self.exact_text ~= nil and self.exact_text:selection() ~= nil
  end
  return self.md_view ~= nil and self.md_view:has_selection()
end

function DocLensView:copy_selection()
  if self.mode == "exact" and self.exact_text then return self.exact_text:copy() end
  if self.mode == "reading" and self.md_view and self.md_view:has_selection() then
    self.md_view:copy_selection()
    return true
  end
  return false
end

return DocLensView
