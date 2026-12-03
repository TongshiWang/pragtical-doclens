-- mod-version:3
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local style = require "core.style"
local View = require "core.view"
local MarkdownView = require "core.markdownview"

local docx_parser = require "plugins.doclens.docx_parser"
local exact_backend = require "plugins.doclens.exact_backend"

---@class plugins.doclens.view : core.view
local DocLensView = View:extend()

DocLensView.context = "session"

local SUPPORTED_WORD = {
  docx = true,
  doc = true,
}

local SUPPORTED_PDF = {
  pdf = true,
}

local function tr(s)
  local locale = package.loaded["plugins.locale_zh_cn"]
  if locale and locale.enabled and type(locale.tr) == "function" then
    return locale.tr(s)
  end
  return s
end

function DocLensView:__tostring()
  return "DocLensView"
end

---Check whether a file path can be opened in DocLens.
---@param path string
---@param include_pdf? boolean
---@return boolean supported
---@return string? ext
function DocLensView.is_supported(path, include_pdf)
  if type(path) ~= "string" then return false end
  local ext = path:match("%.([^.]+)$")
  if not ext then return false end
  ext = ext:lower()
  if SUPPORTED_WORD[ext] then
    return true, ext
  end
  if include_pdf ~= false and SUPPORTED_PDF[ext] then
    return true, ext
  end
  return false
end

local function file_signature(path)
  local info = path and system.get_file_info(path)
  if not info or info.type ~= "file" then return nil end
  return string.format("%s:%s", tostring(info.modified or 0), tostring(info.size or 0))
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
  self.path = common.normalize_path(path)
  local _, ext = DocLensView.is_supported(self.path, true)
  self.ext = ext or "docx"
  self.is_pdf = (self.ext == "pdf")

  self.mode = self.is_pdf and "exact" or (opts.mode == "exact" and "exact" or "reading")
  self.show_revisions = opts.show_revisions == true
  self.on_mode_changed = opts.on_mode_changed

  self.signature = file_signature(self.path)
  self.last_watch_check = system.get_time()

  self.loading = false
  self.loading_message = ""
  self.error_message = nil
  self.load_generation = 0

  -- Reading mode state
  self.unzip_dir = nil
  self.converted_docx = nil
  self.md_view = nil
  self.parse_stats = nil
  self.outline = {}
  self.reading_ready = false

  -- Exact layout mode state
  self.exact_pages = {}
  self.exact_backend_used = nil
  self.exact_cache_hit = false
  self.exact_ready = false
  self.zoom_mode = "fit" -- "fit" | "fixed"
  self.zoom_scale = 1.0
  self.exact_content_w = 0
  self.exact_content_h = 0
  self.current_page = 1
  self.pending_scroll_ratio = nil

  -- Toolbar interaction state
  self.toolbar_buttons = {}
  self.hovered_btn_id = nil

  self:load_current_mode(false)
end

function DocLensView:toolbar_height()
  return common.round(34 * SCALE)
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
  local scroll_y = self.mode == "reading" and (self.md_view and self.md_view.scroll.to.y or 0) or self.scroll.to.y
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
  local view = DocLensView(state.path, {
    mode = state.mode,
    show_revisions = state.show_revisions,
  })
  view.zoom_mode = state.zoom_mode or "fit"
  view.zoom_scale = tonumber(state.zoom_scale) or 1.0
  if state.mode == "exact" and state.scroll_y then
    view.scroll.y, view.scroll.to.y = state.scroll_y, state.scroll_y
  end
  return view
end

function DocLensView:get_config()
  return config.plugins.doclens or {}
end

function DocLensView:get_scroll_ratio()
  if self.mode == "reading" and self.md_view then
    local max_y = math.max(1, self.md_view:get_scrollable_size() - self.md_view.size.y)
    return common.clamp(self.md_view.scroll.to.y / max_y, 0, 1)
  elseif self.mode == "exact" then
    local th = self:toolbar_height()
    local max_y = math.max(1, self:get_scrollable_size() - math.max(1, self.size.y - th))
    return common.clamp(self.scroll.to.y / max_y, 0, 1)
  end
  return 0
end

function DocLensView:apply_scroll_ratio(ratio)
  if not ratio or ratio <= 0 then return end
  if self.mode == "reading" and self.md_view and self.md_view:is_ready() then
    local max_y = math.max(0, self.md_view:get_scrollable_size() - self.md_view.size.y)
    local target = ratio * max_y
    self.md_view.scroll.y = target
    self.md_view.scroll.to.y = target
    self.pending_scroll_ratio = nil
  elseif self.mode == "exact" and self.exact_ready then
    local th = self:toolbar_height()
    local max_y = math.max(0, self:get_scrollable_size() - math.max(1, self.size.y - th))
    local target = ratio * max_y
    self.scroll.y = target
    self.scroll.to.y = target
    self.pending_scroll_ratio = nil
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
  local prev_scroll_y = self.md_view and self.md_view.scroll.to.y or 0
  local mv = MarkdownView({ text = md_text, title = self:get_name() })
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
  if prev_scroll_y > 0 and not self.pending_scroll_ratio then
    mv.scroll.y = prev_scroll_y
    mv.scroll.to.y = prev_scroll_y
  end
end

function DocLensView:parse_and_mount_docx(docx_path, force_unzip)
  local cache_dir = exact_backend.cache_dir_for(self.path)
  local unzip_dir = cache_dir .. PATHSEP .. "unzipped"
  local sig_file = unzip_dir .. PATHSEP .. ".doclens_sig"

  local need_unzip = force_unzip == true
  if not need_unzip then
    local fh = io.open(sig_file, "rb")
    local existing_sig = fh and fh:read("*a")
    if fh then fh:close() end
    local doc_info = system.get_file_info(unzip_dir .. "/word/document.xml")
    if existing_sig ~= self.signature or not doc_info then
      need_unzip = true
    end
  end

  if need_unzip then
    local ok_u, uerr = docx_parser.unzip(docx_path, unzip_dir)
    if not ok_u then
      return false, uerr
    end
    local fh = io.open(sig_file, "wb")
    if fh then
      fh:write(self.signature or "")
      fh:close()
    end
  end

  local parsed, perr = docx_parser.unpacked_to_markdown(unzip_dir, {
    show_revisions = self.show_revisions,
  })
  if not parsed then
    return false, perr
  end

  self.unzip_dir = unzip_dir
  self.parse_stats = parsed.stats
  self.outline = parsed.outline or {}
  self:attach_markdown(parsed.markdown, unzip_dir)
  self.reading_ready = true
  return true
end

function DocLensView:load_reading_mode(force)
  local gen = self.load_generation + 1
  self.load_generation = gen
  self.error_message = nil

  local fmt = docx_parser.detect_format(self.path)
  if self.ext == "docx" and fmt == "ole" then
    self.loading = false
    self.error_message = tr("This .docx file is encrypted / password-protected and cannot be opened without a password.")
    core.redraw = true
    return
  end

  self.loading = true
  self.loading_message = tr("Loading Reading Mode...")
  core.redraw = true

  local cfg = self:get_config()
  core.add_thread(function()
    if self.load_generation ~= gen then return end
    local source_docx = self.path
    if self.ext == "doc" then
      self.loading_message = tr("Converting legacy .doc for Reading Mode...")
      core.redraw = true
      local done, conv_path, conv_err = false, nil, nil
      exact_backend.convert_doc_to_docx(self.path, {
        backend = cfg.exact_backend or "auto",
        force = force,
      }, function(out_docx, err)
        conv_path, conv_err = out_docx, err
        done = true
      end)
      while not done do
        coroutine.yield(0.03)
        if self.load_generation ~= gen then return end
      end
      if not conv_path then
        self.loading = false
        self.error_message = conv_err or tr("Failed to convert legacy .doc file.")
        core.redraw = true
        return
      end
      source_docx = conv_path
      self.converted_docx = conv_path
    end

    local ok, err = self:parse_and_mount_docx(source_docx, force)
    if self.load_generation ~= gen then return end
    self.loading = false
    if not ok then
      self.error_message = err or tr("Failed to parse document.")
    elseif self.pending_scroll_ratio then
      core.add_thread(function()
        for _ = 1, 20 do
          if self.md_view and self.md_view:is_ready() then break end
          coroutine.yield(0.02)
        end
        self:apply_scroll_ratio(self.pending_scroll_ratio)
        core.redraw = true
      end)
    end
    core.redraw = true
  end)
end

function DocLensView:load_exact_mode(force)
  local gen = self.load_generation + 1
  self.load_generation = gen
  self.error_message = nil
  self.loading = true
  self.loading_message = self.is_pdf
    and tr("Rendering PDF pages...")
    or tr("Rendering Exact Layout via Office/PDF...")
  core.redraw = true

  local cfg = self:get_config()
  local render_scale = tonumber(cfg.render_scale) or 2.0

  exact_backend.prepare_exact(self.path, {
    scale = render_scale,
    backend = cfg.exact_backend or "auto",
    force = force,
  }, function(res, err)
    if self.load_generation ~= gen then return end
    if not res then
      self.loading = false
      self.error_message = err or tr("Exact Layout rendering failed.")
      core.redraw = true
      return
    end

    self.exact_backend_used = res.backend
    self.exact_cache_hit = res.cache_hit == true

    core.add_thread(function()
      local pages = {}
      for _, pinfo in ipairs(res.pages or {}) do
        if self.load_generation ~= gen then return end
        local img, lerr = canvas.load_image(pinfo.path)
        if img then
          local iw, ih = img:get_size()
          pages[#pages + 1] = {
            index = #pages + 1,
            path = pinfo.path,
            image = img,
            orig_w = iw,
            orig_h = ih,
            scaled_image = nil,
            scaled_w = 0,
            scaled_h = 0,
            y_offset = 0,
          }
        else
          core.warn("DocLens: failed to load page image %s: %s", tostring(pinfo.path), tostring(lerr))
        end
        coroutine.yield(0)
      end

      if self.load_generation ~= gen then return end
      self.loading = false
      if #pages == 0 then
        self.error_message = tr("No rendered pages could be loaded.")
      else
        self.exact_pages = pages
        self.exact_ready = true
        self:layout_exact_pages()
        if self.pending_scroll_ratio then
          self:apply_scroll_ratio(self.pending_scroll_ratio)
        end
      end
      core.redraw = true
    end)
  end)
end

function DocLensView:load_current_mode(force)
  self.signature = file_signature(self.path)
  if self.mode == "exact" then
    self:load_exact_mode(force)
  else
    self:load_reading_mode(force)
  end
end

function DocLensView:set_mode(target_mode)
  if self.is_pdf then return end
  if target_mode ~= "reading" and target_mode ~= "exact" then return end
  if self.mode == target_mode then return end

  self.pending_scroll_ratio = self:get_scroll_ratio()
  self.mode = target_mode
  if self.on_mode_changed then
    pcall(self.on_mode_changed, target_mode)
  end

  if target_mode == "reading" and self.reading_ready and self.md_view then
    self.error_message = nil
    self.loading = false
    self:sync_md_geometry()
    self:apply_scroll_ratio(self.pending_scroll_ratio)
  elseif target_mode == "exact" and self.exact_ready and #self.exact_pages > 0 then
    self.error_message = nil
    self.loading = false
    self:layout_exact_pages()
    self:apply_scroll_ratio(self.pending_scroll_ratio)
  else
    self:load_current_mode(false)
  end
  core.redraw = true
end

function DocLensView:toggle_mode()
  if self.is_pdf then return end
  self:set_mode(self.mode == "reading" and "exact" or "reading")
end

function DocLensView:toggle_revisions()
  if self.is_pdf then return end
  self.show_revisions = not self.show_revisions
  if self.reading_ready and self.unzip_dir then
    local parsed = docx_parser.unpacked_to_markdown(self.unzip_dir, {
      show_revisions = self.show_revisions,
    })
    if parsed then
      self.parse_stats = parsed.stats
      self.outline = parsed.outline or {}
      self:attach_markdown(parsed.markdown, self.unzip_dir)
    end
  end
  core.redraw = true
end

function DocLensView:reload(force)
  self.reading_ready = false
  self.exact_ready = false
  self.exact_pages = {}
  self:load_current_mode(force ~= false)
end

function DocLensView:layout_exact_pages()
  if #self.exact_pages == 0 then
    self.exact_content_w = 0
    self.exact_content_h = 0
    return
  end

  local pad_x = style.padding.x * 1.5
  local pad_y = style.padding.y
  local gap_y = common.round(14 * SCALE)
  local avail_w = math.max(180, (self.size.x > 0 and self.size.x or 900) - pad_x * 2)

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
    target_w = common.clamp(target_w, 120, 4800)
    local ratio = p.orig_h / math.max(1, p.orig_w)
    local target_h = common.clamp(common.round(target_w * ratio), 80, 6400)
    target_w = common.round(target_h / ratio)

    if p.scaled_w ~= target_w or p.scaled_h ~= target_h or not p.scaled_image then
      if target_w == p.orig_w and target_h == p.orig_h then
        p.scaled_image = p.image
      else
        local ok_s, scaled = pcall(function() return p.image:scaled(target_w, target_h, "linear") end)
        p.scaled_image = (ok_s and scaled) or p.image:scaled(target_w, target_h, "nearest")
      end
      p.scaled_w = target_w
      p.scaled_h = target_h
    end

    p.y_offset = cur_y
    cur_y = cur_y + target_h + gap_y
    if target_w > max_page_w then max_page_w = target_w end
  end

  self.exact_content_w = max_page_w + pad_x * 2
  self.exact_content_h = cur_y - gap_y + pad_y
end

function DocLensView:zoom_in()
  if self.mode ~= "exact" then return end
  if self.zoom_mode == "fit" and self.exact_pages[1] then
    local p = self.exact_pages[1]
    local base_display_w = math.min(p.orig_w, common.round(794 * SCALE))
    self.zoom_scale = common.clamp((p.scaled_w or base_display_w) / math.max(1, base_display_w), 0.5, 3.0)
  end
  self.zoom_mode = "fixed"
  self.zoom_scale = common.clamp(common.round((self.zoom_scale + 0.15) * 100) / 100, 0.5, 3.0)
  self:layout_exact_pages()
  core.redraw = true
end

function DocLensView:zoom_out()
  if self.mode ~= "exact" then return end
  if self.zoom_mode == "fit" and self.exact_pages[1] then
    local p = self.exact_pages[1]
    local base_display_w = math.min(p.orig_w, common.round(794 * SCALE))
    self.zoom_scale = common.clamp((p.scaled_w or base_display_w) / math.max(1, base_display_w), 0.5, 3.0)
  end
  self.zoom_mode = "fixed"
  self.zoom_scale = common.clamp(common.round((self.zoom_scale - 0.15) * 100) / 100, 0.5, 3.0)
  self:layout_exact_pages()
  core.redraw = true
end

function DocLensView:zoom_fit()
  if self.mode ~= "exact" then return end
  self.zoom_mode = "fit"
  self.zoom_scale = 1.0
  self:layout_exact_pages()
  core.redraw = true
end

function DocLensView:scroll_to_page(page_idx)
  if self.mode ~= "exact" or #self.exact_pages == 0 then return end
  page_idx = common.clamp(page_idx, 1, #self.exact_pages)
  local p = self.exact_pages[page_idx]
  if p then
    self.scroll.to.y = math.max(0, p.y_offset - style.padding.y / 2)
    self.current_page = page_idx
    core.redraw = true
  end
end

function DocLensView:next_page()
  self:scroll_to_page((self.current_page or 1) + 1)
end

function DocLensView:prev_page()
  self:scroll_to_page((self.current_page or 1) - 1)
end

function DocLensView:get_scrollable_size()
  if self.mode ~= "exact" then
    return 0
  end
  return self.exact_content_h or 0
end

function DocLensView:get_h_scrollable_size()
  if self.mode ~= "exact" then
    return 0
  end
  return self.exact_content_w or 0
end

function DocLensView:get_content_bounds()
  local th = self:toolbar_height()
  return self.position.x, self.position.y + th, self.size.x, math.max(0, self.size.y - th)
end

function DocLensView:update()
  DocLensView.super.update(self)

  -- Auto-reload if the file changes externally (e.g. edited by Word or MCP)
  local cfg = self:get_config()
  if cfg.auto_reload and self.path then
    local now = system.get_time()
    if now - (self.last_watch_check or 0) >= 1.5 then
      self.last_watch_check = now
      local cur_sig = file_signature(self.path)
      if cur_sig and self.signature and cur_sig ~= self.signature and not self.loading then
        self.signature = cur_sig
        self:reload(true)
      end
    end
  end

  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    self.md_view:update()
  elseif self.mode == "exact" and self.exact_ready and #self.exact_pages > 0 then
    local prev_w = self._last_exact_layout_w
    if prev_w ~= self.size.x then
      self._last_exact_layout_w = self.size.x
      if self.zoom_mode == "fit" then
        self:layout_exact_pages()
      end
    end
    local view_mid = self.scroll.y + math.max(0, self.size.y - self:toolbar_height()) * 0.35
    for i, p in ipairs(self.exact_pages) do
      if view_mid >= p.y_offset then
        self.current_page = i
      end
    end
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

  if not self.is_pdf then
    add_btn("reading", tr("Reading Mode"), self.mode == "reading", false, function()
      self:set_mode("reading")
    end)
    add_btn("exact", tr("Exact Layout"), self.mode == "exact", false, function()
      self:set_mode("exact")
    end)
    if self.mode == "reading" then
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

  -- Right-aligned Refresh & Open External buttons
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
  for _, b in ipairs(self.toolbar_buttons) do
    local hovered = (self.hovered_btn_id == b.id) and not b.disabled
    local fill, border, text_color
    if b.active then
      fill = style.island_tab_active_bg or style.selection
      border = style.island_tab_active_bd or style.accent
      text_color = style.text
    elseif hovered then
      fill = style.line_highlight
      border = style.divider
      text_color = style.text
    else
      fill = style.background
      border = style.divider
      text_color = b.disabled and style.dim or style.text
    end
    draw_rounded_pill(b.x, b.y, b.w, b.h, common.round(6 * SCALE), fill, border)
    common.draw_text(style.font, text_color, b.label, "center", b.x, b.y, b.w, b.h)
  end

  -- Status badge on exact layout mode
  if self.mode == "exact" and self.exact_ready and #self.exact_pages > 0 then
    local zoom_pct = (self.zoom_mode == "fit") and tr("Fit") or string.format("%d%%", common.round(self.zoom_scale * 100))
    local info_text = string.format("%d / %d  (%s)", self.current_page or 1, #self.exact_pages, zoom_pct)
    local iw = style.font:get_width(info_text)
    local ix = (self.toolbar_right_used or px) + common.round(8 * SCALE)
    local max_right = self.position.x + self.size.x - common.round(120 * SCALE)
    if ix + iw < max_right then
      common.draw_text(style.font, style.dim, info_text, "left", ix, py, iw + 10, th)
    end
  end
end

function DocLensView:draw_centered_message(title, detail, is_error)
  local bx, by, bw, bh = self:get_content_bounds()
  local card_w = math.min(common.round(540 * SCALE), math.max(220, bw - style.padding.x * 4))
  local card_h = common.round(128 * SCALE)
  local cx = bx + math.floor((bw - card_w) / 2)
  local cy = by + math.floor((bh - card_h) / 2)
  draw_rounded_pill(cx, cy, card_w, card_h, common.round(10 * SCALE), style.background2, is_error and style.error or style.divider)
  local ty = cy + common.round(24 * SCALE)
  common.draw_text(style.font, is_error and style.error or style.accent, title, "center", cx + 16, ty, card_w - 32, style.font:get_height())
  if detail and detail ~= "" then
    common.draw_text(style.font, style.text, detail, "center", cx + 16, ty + common.round(34 * SCALE), card_w - 32, style.font:get_height() * 2)
  end
end

function DocLensView:draw_exact_pages()
  local bx, by, bw, bh = self:get_content_bounds()
  core.push_clip_rect(bx, by, bw, bh)
  local ox, oy = self:get_content_offset()
  local content_top = by + self.scroll.y
  local content_bot = content_top + bh
  local page_start_y_base = oy + self:toolbar_height()

  for _, p in ipairs(self.exact_pages) do
    local p_top = p.y_offset
    local p_bot = p_top + p.scaled_h
    if p_bot >= self.scroll.y - 60 and p_top <= self.scroll.y + bh + 60 then
      local draw_x
      if p.scaled_w + style.padding.x * 2 <= bw then
        draw_x = bx + math.floor((bw - p.scaled_w) / 2)
      else
        draw_x = ox + math.floor(style.padding.x * 1.5)
      end
      local draw_y = page_start_y_base + p.y_offset
      -- Subtle drop shadow / page border
      renderer.draw_rect(draw_x - 1, draw_y - 1, p.scaled_w + 2, p.scaled_h + 2, style.divider)
      renderer.draw_rect(draw_x, draw_y, p.scaled_w, p.scaled_h, { 255, 255, 255, 255 })
      if p.scaled_image then
        renderer.draw_canvas(p.scaled_image, draw_x, draw_y)
      end
    end
  end

  core.pop_clip_rect()
  self:draw_scrollbar()
end

function DocLensView:draw()
  self:draw_background(style.background)

  local bx, by, bw, bh = self:get_content_bounds()
  if self.loading then
    self:draw_centered_message(self.loading_message or tr("Loading..."), self.path and (self.path:match("([^/\\]+)$") or "") or "", false)
  elseif self.error_message then
    self:draw_centered_message(tr("Unable to Display Document"), self.error_message, true)
  elseif self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    core.push_clip_rect(bx, by, bw, bh)
    self.md_view:draw()
    core.pop_clip_rect()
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

function DocLensView:on_mouse_pressed(button, x, y, clicks)
  local btn = (button == "left") and self:hit_toolbar_button(x, y)
  if btn and btn.action then
    btn.action()
    return true
  end
  if y < self.position.y + self:toolbar_height() then
    return true
  end
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    return self.md_view:on_mouse_pressed(button, x, y, clicks)
  end
  return DocLensView.super.on_mouse_pressed(self, button, x, y, clicks)
end

function DocLensView:on_mouse_released(button, x, y)
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    return self.md_view:on_mouse_released(button, x, y)
  end
  return DocLensView.super.on_mouse_released(self, button, x, y)
end

function DocLensView:on_mouse_moved(x, y, dx, dy)
  local btn = self:hit_toolbar_button(x, y)
  local new_hov = btn and btn.id or nil
  if new_hov ~= self.hovered_btn_id then
    self.hovered_btn_id = new_hov
    core.redraw = true
  end
  if y < self.position.y + self:toolbar_height() and not (self.md_view and self.md_view.selecting) then
    self.cursor = new_hov and "hand" or "arrow"
    return true
  end
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    local res = self.md_view:on_mouse_moved(x, y, dx, dy)
    self.cursor = self.md_view.cursor or "ibeam"
    return res
  end
  self.cursor = "arrow"
  return DocLensView.super.on_mouse_moved(self, x, y, dx, dy)
end

function DocLensView:on_mouse_left()
  if self.hovered_btn_id then
    self.hovered_btn_id = nil
    core.redraw = true
  end
  if self.md_view then
    self.md_view:on_mouse_left()
  end
  DocLensView.super.on_mouse_left(self)
end

function DocLensView:on_mouse_capture_lost()
  if self.md_view then
    self.md_view:on_mouse_capture_lost()
  end
  DocLensView.super.on_mouse_capture_lost(self)
end

function DocLensView:on_mouse_wheel(y, x)
  if self.mode == "reading" and self.md_view then
    self:sync_md_geometry()
    return self.md_view:on_mouse_wheel(y, x)
  end
  local keymap = require "core.keymap"
  if keymap.modkeys["ctrl"] then
    if y > 0 then
      self:zoom_in()
    elseif y < 0 then
      self:zoom_out()
    end
    return true
  end
  return DocLensView.super.on_mouse_wheel(self, y, x)
end

function DocLensView:has_selection()
  return self.mode == "reading" and self.md_view ~= nil and self.md_view:has_selection()
end

function DocLensView:copy_selection()
  if self.mode == "reading" and self.md_view and self.md_view:has_selection() then
    self.md_view:copy_selection()
    return true
  end
  return false
end

return DocLensView
