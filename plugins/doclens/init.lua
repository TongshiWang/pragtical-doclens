-- mod-version:3 -- priority:105
local core = require "core"
local cli = require "core.cli"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local storage = require "core.storage"
local style = require "core.style"
local StatusView = require "core.statusview"
local MenuView = require "core.menuview"

-- Lazy heavy modules: loaded only when a DocLens document/view/action is actually used.
local _DocLensView, _exact_backend, _host_compat = nil, nil, nil
local function doclens_view()
  if not _DocLensView then _DocLensView = require "plugins.doclens.view" end
  return _DocLensView
end
local function exact_backend_mod()
  if not _exact_backend then
    _exact_backend = require "plugins.doclens.exact_backend"
    -- Defer stale cache pruning until the backend is first used.
    local eb = _exact_backend
    if not eb.__doclens_startup_prune_scheduled then
      eb.__doclens_startup_prune_scheduled = true
      core.add_thread(function()
        coroutine.yield(3.0)
        pcall(eb.prune_disk_cache)
      end)
    end
  end
  return _exact_backend
end
local function host_compat_mod()
  if not _host_compat then _host_compat = require "plugins.doclens.host_compat" end
  return _host_compat
end
-- Fast pure-Lua file-kind check matching DocLensView.get_kind/is_supported without
-- requiring view.lua (which pulls parsers and backend code).
local DOCLENS_KIND_BY_EXT = {
  docx = "word_ooxml", docm = "word_ooxml", dotx = "word_ooxml", dotm = "word_ooxml",
  doc = "word_convert", dot = "word_convert", rtf = "word_convert",
  odt = "word_convert", wps = "word_convert", wpt = "word_convert",
  pptx = "pres_ooxml", ppsx = "pres_ooxml",
  ppt = "pres_convert", pps = "pres_convert", odp = "pres_convert",
  pdf = "pdf",
}
local function doclens_is_supported(path, include_pdf, include_pres)
  if type(path) ~= "string" then return false end
  local ext = path:match("%.([^.]+)$")
  if not ext then return false end
  ext = ext:lower()
  local kind = DOCLENS_KIND_BY_EXT[ext]
  if not kind then return false end
  if kind == "pdf" then return include_pdf ~= false, ext end
  if kind == "pres_ooxml" or kind == "pres_convert" then
    return include_pres ~= false, ext
  end
  return true, ext
end


config.plugins.doclens = common.merge({
  enabled = true,
  default_mode = "reading",
  os_open_mode = "default",
  show_revisions = false,
  exact_backend = "auto",
  preload_exact_in_reading = false,
  warm_word_runtime = false,
  exact_text_layer = true,
  persist_home_preview_cache = false,
  render_scale = "1.5",
  canvas_memory_budget_mb = "128",
  global_canvas_memory_budget_mb = "256",
  disk_cache_limit_mb = "512",
  auto_reload = true,
  handle_pdf = true,
  handle_presentations = true,
}, config.plugins.doclens)

local cfg = config.plugins.doclens

local function norm_key(path)
  local p = common.normalize_path(path or "")
  if PLATFORM == "Windows" then
    local ok, low = pcall(string.ulower, p)
    return ok and low or p:lower()
  end
  return p
end

-- Capture OS CLI file arguments at load time so deferred CLI opens are tagged source = "os"
local pending_cli_os_files = {}
for _, arg in ipairs(cli and cli.unhandled_arguments or {}) do
  if type(arg) == "string" and arg ~= "" then
    local clean = arg:gsub("[/\\]+$", "")
    local abs = system.absolute_path(clean) or clean
    pending_cli_os_files[norm_key(clean)] = true
    pending_cli_os_files[norm_key(abs)] = true
  end
end

local function load_last_mode()
  local ok, data = pcall(storage.load, "doclens", "state")
  if ok and type(data) == "table" and (data.last_mode == "reading" or data.last_mode == "exact") then
    return data.last_mode
  end
  return "reading"
end

local function save_last_mode(mode)
  if mode ~= "reading" and mode ~= "exact" then return end
  pcall(storage.save, "doclens", "state", { last_mode = mode })
end

---Determine which view mode ("reading" | "exact") to open for a file path & source.
---@param path string
---@param source? '"internal"'|'"os"'
---@return '"reading"'|'"exact"'
local function resolve_open_mode(path, source)
  local _, ext = doclens_is_supported(path, true, true)
  if ext == "pdf" then
    return "exact"
  end
  local policy = cfg.default_mode or "reading"
  if source == "os" and cfg.os_open_mode and cfg.os_open_mode ~= "default" then
    policy = cfg.os_open_mode
  end
  if policy == "last" then
    return load_last_mode()
  end
  if policy == "exact" then
    return "exact"
  end
  return "reading"
end

local function find_existing_view(abs_path)
  local target_k = norm_key(abs_path)
  for _, v in ipairs(core.root_view.root_node:get_children()) do
    if v:is(doclens_view()) and v.path and norm_key(v.path) == target_k then
      return v, core.root_view.root_node:get_node_for_view(v)
    end
  end
  return nil, nil
end

local function to_abs_normalized(filename)
  local norm = common.normalize_path(filename or "")
  if common.is_absolute_path(norm) then
    return norm
  end
  local project = core.root_project()
  local abs = project and project:absolute_path(norm) or system.absolute_path(norm) or norm
  return common.normalize_path(abs)
end

---Open a .docx / .doc / .pdf file inside a DocLensView tab.
---@param filename string
---@param opts? { mode?: '"reading"'|'"exact"', source?: '"internal"'|'"os"' }
---@return plugins.doclens.view?
local function open_document(filename, opts)
  opts = opts or {}
  local abs_path = to_abs_normalized(filename)

  local existing, existing_node = find_existing_view(abs_path)
  if existing and existing_node then
    existing_node:set_active_view(existing)
    if opts.mode and existing.mode ~= opts.mode then
      existing:set_mode(opts.mode)
    end
    return existing
  end

  local mode = opts.mode or resolve_open_mode(abs_path, opts.source or "internal")
  local show_rev = cfg.show_revisions == true
  if opts.show_revisions ~= nil then
    show_rev = opts.show_revisions == true
  end
  local view = doclens_view()(abs_path, {
    mode = mode,
    show_revisions = show_rev,
    on_mode_changed = save_last_mode,
  })
  local node = core.root_view:get_active_node_default()
  node:add_view(view)
  core.root_view.root_node:update_layout()
  core.set_active_view(view)
  return view
end

--------------------------------------------------------------------------------
-- Guarded host compatibility layer (core.open_file, scoped core.open_doc, shutdown)
--------------------------------------------------------------------------------
local function consume_cli_os_flag(filename)
  local k = norm_key(filename)
  local abs_k = norm_key(system.absolute_path(filename) or filename)
  local is_cli_os = pending_cli_os_files[k] or pending_cli_os_files[abs_k]
  pending_cli_os_files[k] = nil
  pending_cli_os_files[abs_k] = nil
  return is_cli_os == true
end

local host_compat = host_compat_mod()
host_compat.install({
  is_enabled = function() return cfg.enabled == true end,
  is_supported = function(filename) return doclens_is_supported(filename, cfg.handle_pdf, cfg.handle_presentations) end,
  open_document = open_document,
  from_state = function(state) return doclens_view().from_state(state) end,
  consume_cli_os_flag = consume_cli_os_flag,
  to_abs_normalized = to_abs_normalized,
})

host_compat.register_shutdown(function()
  local View = package.loaded["plugins.doclens.view"]
  if View and core.root_view and core.root_view.root_node then
    for _, v in ipairs(core.root_view.root_node:get_children()) do
      if v:is(View) and v.dispose then
        pcall(v.dispose, v)
      end
    end
  end
  local eb = package.loaded["plugins.doclens.exact_backend"]
  if eb and type(eb.shutdown_worker) == "function" then
    pcall(eb.shutdown_worker)
  end
end)

--------------------------------------------------------------------------------
-- Commands, Keybindings, TreeView Context Menu, View Menu & StatusView
--------------------------------------------------------------------------------
-- Space is not an SDL modifier. Track its press/release and clear it on focus loss
-- so switching applications while holding Space cannot leave the viewer in hand mode.
local host_on_event = core.on_event
function core.on_event(event, ...)
  local key = (...)
  if (event == "keypressed" and key == "space")
     or (event == "keyreleased" and key == "space") or event == "focuslost" then
    local View = package.loaded["plugins.doclens.view"]
    if View then
      View.space_down = (event == "keypressed" and key == "space") or nil
    end
  end
  return host_on_event(event, ...)
end

local function is_doclens_class(view)
  local View = package.loaded["plugins.doclens.view"]
  return View ~= nil and view ~= nil and view:is(View)
end

local function active_doclens()
  if core.active_view and is_doclens_class(core.active_view) then
    return true, core.active_view
  end
  return false
end

command.add(active_doclens, {
  ["doclens:toggle-mode"] = function(v) v:toggle_mode() end,
  ["doclens:reading-mode"] = function(v) v:set_mode("reading") end,
  ["doclens:exact-mode"] = function(v) v:set_mode("exact") end,
  ["doclens:toggle-revisions"] = function(v) v:toggle_revisions() end,
  ["doclens:reload"] = function(v) v:reload(true) end,
  ["doclens:zoom-in"] = function(v) v:zoom_in() end,
  ["doclens:zoom-out"] = function(v) v:zoom_out() end,
  ["doclens:zoom-fit"] = function(v) v:zoom_fit() end,
  ["doclens:next-page"] = function(v) v:next_page() end,
  ["doclens:prev-page"] = function(v) v:prev_page() end,
  ["doclens:open-external"] = function(v)
    if v.path then doclens_view().open_in_system(v.path) end
  end,
  ["doclens:open-with"] = function(v)
    if v.path then doclens_view().open_with_other_app(v.path) end
  end,
  ["doclens:reveal-in-folder"] = function(v)
    if v.path then doclens_view().reveal_in_folder(v.path) end
  end,
})

local function active_exact()
  local ok, v = active_doclens()
  if ok and v.mode == "exact" and v.exact_ready then return true, v end
  return false
end
local function active_search()
  local ok, v = active_exact()
  if ok and v.exact_text and v.exact_text.find.open then return true, v.exact_text end
  return false
end
command.add(active_exact, {
  ["doclens:toggle-fullscreen"] = function(v) v:toggle_fullscreen() end,
  ["doclens:find"] = function(v) v:open_exact_search() end,
  ["doclens:find-next"] = function(v)
    if not v.exact_text or not v.exact_text.find.open then v:open_exact_search() end
    if v.exact_text then v.exact_text:step(1) end
  end,
  ["doclens:find-previous"] = function(v)
    if not v.exact_text or not v.exact_text.find.open then v:open_exact_search() end
    if v.exact_text then v.exact_text:step(-1) end
  end,
})
local find_commands = {
  ["doclens:find-paste"] = function(t) t:input(system.get_clipboard()) end,
  ["doclens:find-enter"] = function(t) t:step(1) end,
  ["doclens:find-shift-enter"] = function(t) t:step(-1) end,
}
for _, action in ipairs({"backspace", "delete", "left", "right", "home", "end"}) do
  find_commands["doclens:find-" .. action] = function(t) t:edit(action) end
end
command.add(active_search, find_commands)
command.add(function()
  local ok, v = active_doclens()
  if ok and ((v.exact_text and v.exact_text.find.open) or v:is_fullscreen()) then return true, v end
  return false
end, {
  ["doclens:escape"] = function(v)
    if not v:close_exact_search() then v:leave_fullscreen() end
  end,
})

command.add(function()
  local ok, v = active_doclens()
  if ok and v:has_selection() then return true, v end
  return false
end, {
  ["doclens:copy"] = function(v) v:copy_selection() end,
})

command.add(nil, {
  ["doclens:clear-cache"] = function()
    local res = exact_backend_mod().clear_cache() or {}
    if (res.skipped_active or 0) > 0 then
      core.log("DocLens cache cleared (%d removed, %d open tab(s) kept).", res.removed_dirs or 0, res.skipped_active)
    else
      core.log("DocLens cache cleared (%d entries removed).", res.removed_dirs or 0)
    end
  end,
})

keymap.add {
  ["ctrl+shift+m"] = "doclens:toggle-mode",
  ["ctrl+alt+r"] = "doclens:toggle-revisions",
  ["f5"] = "doclens:reload",
  ["ctrl+="] = "doclens:zoom-in",
  ["ctrl+-"] = "doclens:zoom-out",
  ["ctrl+0"] = "doclens:zoom-fit",
  ["pagedown"] = "doclens:next-page",
  ["pageup"] = "doclens:prev-page",
  ["ctrl+c"] = "doclens:copy",
  ["ctrl+shift+f11"] = "doclens:toggle-fullscreen",
  ["ctrl+f"] = "doclens:find",
  ["f3"] = "doclens:find-next",
  ["shift+f3"] = "doclens:find-previous",
  ["return"] = "doclens:find-enter",
  ["shift+return"] = "doclens:find-shift-enter",
  ["escape"] = "doclens:escape",
  ["left"] = "doclens:find-left",
  ["right"] = "doclens:find-right",
  ["home"] = "doclens:find-home",
  ["end"] = "doclens:find-end",
  ["backspace"] = "doclens:find-backspace",
  ["delete"] = "doclens:find-delete",
  ["ctrl+v"] = "doclens:find-paste",
}

if core.menu_view and core.menu_view.register then
  core.menu_view:register({ "view" }, {
    {
      id = "doclens",
      text = "DocLens",
      items = {
        { id = "dl-toggle", text = "Toggle Reading / Exact Mode", command = "doclens:toggle-mode" },
        { id = "dl-reading", text = "Switch to Reading Mode", command = "doclens:reading-mode" },
        { id = "dl-exact", text = "Switch to Exact Layout Mode", command = "doclens:exact-mode" },
        { id = "dl-revisions", text = "Toggle Revisions & Comments", command = "doclens:toggle-revisions" },
        MenuView.DIVIDER,
        { id = "dl-zoom-fit", text = "Fit Width", command = "doclens:zoom-fit" },
        { id = "dl-zoom-in", text = "Zoom In", command = "doclens:zoom-in" },
        { id = "dl-zoom-out", text = "Zoom Out", command = "doclens:zoom-out" },
        MenuView.DIVIDER,
        { id = "dl-open-with", text = "Open With Other App...", command = "doclens:open-with" },
        { id = "dl-reveal", text = "Show in Folder", command = "doclens:reveal-in-folder" },
        { id = "dl-clear-cache", text = "Clear DocLens Cache", command = "doclens:clear-cache" },
      }
    }
  }, "doclens")
end

-- TreeView context menu entries (choose Reading vs Exact Mode on any .docx/.doc file)
if config.plugins.treeview ~= false then
  local ok_tv, TreeView = pcall(require, "plugins.treeview")
  if ok_tv and TreeView and TreeView.contextmenu then
    local tv_menu = TreeView.contextmenu
    local function tv_word_item()
      local item = TreeView:get_context_item()
      if (core.active_view == TreeView or tv_menu.show_context_menu)
         and item and item.type == "file"
         and doclens_is_supported(item.abs_filename, false, cfg.handle_presentations)
      then
        return item
      end
    end
    tv_menu:register(function() return tv_word_item() ~= nil end, {
      { text = "Open in Reading Mode", command = "doclens:treeview-reading" },
      { text = "Open in Exact Layout Mode", command = "doclens:treeview-exact" },
    })
    command.add(function()
      local item = tv_word_item()
      return item ~= nil, item
    end, {
      ["doclens:treeview-reading"] = function(item)
        open_document(item.abs_filename, { mode = "reading", source = "internal" })
      end,
      ["doclens:treeview-exact"] = function(item)
        open_document(item.abs_filename, { mode = "exact", source = "internal" })
      end,
    })
  end
end

if core.status_view and core.status_view.add_item then
  core.status_view:add_item({
    predicate = function()
      return core.active_view ~= nil and is_doclens_class(core.active_view)
    end,
    name = "doclens:details",
    alignment = StatusView.Item.LEFT,
    get_item = function()
      local v = core.active_view
      if not (v and is_doclens_class(v)) then return {} end
      local mode_label = v.is_pdf and "PDF" or (v.mode == "exact" and "Exact Layout" or "Reading Mode")
      if v.mode == "exact" and v.exact_ready and #v.exact_pages > 0 then
        local count_fmt = v.is_presentation and "Slide %d/%d" or "Page %d/%d"
        if v.is_presentation then
          return {
            style.font, style.accent, mode_label,
            style.text, StatusView.separator,
            string.format(count_fmt, v.current_page or 1, #v.exact_pages),
            StatusView.separator,
            v.exact_backend_used or "auto",
            StatusView.separator,
            "Static · Notes in Reading",
          }
        end
        return {
          style.font, style.accent, mode_label,
          style.text, StatusView.separator,
          string.format(count_fmt, v.current_page or 1, #v.exact_pages),
          StatusView.separator,
          v.exact_backend_used or "auto",
        }
      elseif v.mode == "reading" and v.parse_stats then
        if v.is_presentation then
          return {
            style.font, style.accent, mode_label,
            style.text, StatusView.separator,
            string.format("%d slides · %d notes", v.parse_stats.slides or 0, v.parse_stats.notes or 0),
          }
        end
        return {
          style.font, style.accent, mode_label,
          style.text, StatusView.separator,
          string.format("%d paras · %d tables", v.parse_stats.paragraphs or 0, v.parse_stats.tables or 0),
        }
      end
      return { style.font, style.accent, mode_label }
    end,
    position = 1,
  })
end

--------------------------------------------------------------------------------
-- GUI Settings Spec (Tools > Settings > Plugins > DocLens)
--------------------------------------------------------------------------------
config.plugins.doclens.config_spec = {
  name = "DocLens",
  {
    label = "Enable DocLens Viewer",
    description = "Open Office documents (.docx/.doc/.rtf/.odt), slides (.pptx/.ppt/.ppsx/.odp), and PDFs inside dual-mode DocLens tabs.",
    path = "enabled",
    type = "toggle",
    default = true,
  },
  {
    label = "Default View Mode",
    description = "Choose which mode launches by default when opening a document or presentation.",
    path = "default_mode",
    type = "selection",
    default = "reading",
    values = {
      { "Reading Mode", "reading" },
      { "Exact Layout Mode", "exact" },
      { "Remember Last Used Mode", "last" },
    },
  },
  {
    label = "OS 'Open With' Mode",
    description = "Mode used when opening documents from OS Explorer double-click or CLI.",
    path = "os_open_mode",
    type = "selection",
    default = "default",
    values = {
      { "Follow Default View Mode", "default" },
      { "Reading Mode", "reading" },
      { "Exact Layout Mode", "exact" },
      { "Remember Last Used Mode", "last" },
    },
  },
  {
    label = "Show Revisions & Comments by Default",
    description = "Display tracked changes ({++ins++} / {--del--}) and comments in Reading Mode, and include Word native markup when exporting Exact Layout PDFs.",
    path = "show_revisions",
    type = "toggle",
    default = false,
  },
  {
    label = "Exact Layout Backend",
    description = "Engine used to render high-fidelity layout pages (Word / PowerPoint / WPS / LibreOffice).",
    path = "exact_backend",
    type = "selection",
    default = "auto",
    values = {
      { "Auto (Office -> WPS -> LibreOffice)", "auto" },
      { "Microsoft Office (Word / PowerPoint COM)", "word" },
      { "WPS Office (Local COM)", "wps" },
      { "LibreOffice (Cross-Platform)", "libreoffice" },
    },
  },
  {
    label = "Preload Exact Layout in Reading Mode / 阅读模式后台预导出",
    description = "Opt in: idle PDF export and first-page rendering; ~350–450 MiB peak private memory (working set can be higher); cached sample switch <50 ms. / 按需启用：峰值额外私有内存约 350–450 MiB（工作集可能更高）；样本热命中切换 <50 ms。",
    path = "preload_exact_in_reading",
    type = "toggle",
    default = false,
    on_apply = function(value)
      local V = package.loaded["plugins.doclens.view"]
      if V then V.update_acceleration_setting("preload", value) end
    end,
  },
  {
    label = "Warm Private Word Runtime / 预热私有 Word 进程",
    description = "Opt in: keep isolated Word warm; ~220 MiB extra private memory (working set can be higher); sample switch ~2 s. / 按需启用：额外私有内存约 220 MiB（工作集可能更高）；样本切入准确格式约 2 秒。",
    path = "warm_word_runtime",
    type = "toggle",
    default = false,
    on_apply = function(value)
      local eb = package.loaded["plugins.doclens.exact_backend"]
      if value ~= true and eb then eb.drop_word_retention() end
    end,
  },
  {
    label = "Exact Layout Text Layer / 准确格式透明文字层",
    description = "Enable text selection, copy and search (uses local PDFium or pdftotext). Turn off for visual-only previews and panning. / 用本机 PDFium 或 pdftotext 提供选字、复制和搜索；关闭后只显示页面并支持拖拽平移。",
    path = "exact_text_layer",
    type = "toggle",
    default = true,
    on_apply = function(value)
      local V = package.loaded["plugins.doclens.view"]
      if V then V.update_acceleration_setting("text_layer", value) end
    end,
  },
  {
    label = "Persist Home Preview Cache / 持久化首页预览缓存",
    description = "Opt in: save a reusable first-page PDF on disk if the full export is interrupted. / 按需启用：全本导出被中断时，把首页 PDF 保留到磁盘，供下次打开复用。",
    path = "persist_home_preview_cache",
    type = "toggle",
    default = false,
  },
  {
    label = "Exact Mode Render Resolution",
    description = "HiDPI rasterization scale for Exact Layout pages (higher is sharper).",
    path = "render_scale",
    type = "selection",
    default = "1.5",
    values = {
      { "Standard / Fast (1.5x)", "1.5" },
      { "High DPI (2.0x)", "2.0" },
      { "Ultra Crisp (2.5x)", "2.5" },
    },
  },
  {
    label = "Exact Mode Canvas Memory Budget",
    description = "Maximum decoded page bitmap memory kept per tab before LRU eviction (MiB).",
    path = "canvas_memory_budget_mb",
    type = "selection",
    default = "128",
    values = {
      { "64 MiB (Low Memory)", "64" },
      { "128 MiB (Balanced)", "128" },
      { "256 MiB (Large Documents)", "256" },
      { "512 MiB (Ultra)", "512" },
    },
  },
  {
    label = "Global Canvas Memory Budget (All Tabs)",
    description = "Shared RAM cap across all open DocLens tabs; background tabs are evicted first and restored from disk PNGs.",
    path = "global_canvas_memory_budget_mb",
    type = "selection",
    default = "256",
    values = {
      { "128 MiB (Compact)", "128" },
      { "256 MiB (Recommended)", "256" },
      { "512 MiB (Multi-Tab Heavy)", "512" },
      { "1024 MiB (Workstation)", "1024" },
    },
  },
  {
    label = "Disk Cache Size Limit",
    description = "Maximum disk space for cached converted PDFs and rendered pages before pruning oldest closed documents.",
    path = "disk_cache_limit_mb",
    type = "selection",
    default = "512",
    values = {
      { "256 MiB (Minimal)", "256" },
      { "512 MiB (Default)", "512" },
      { "1024 MiB (1 GiB)", "1024" },
      { "2048 MiB (2 GiB)", "2048" },
    },
  },
  {
    label = "Auto Reload Modified Documents",
    description = "Automatically refresh preview when the underlying document changes on disk.",
    path = "auto_reload",
    type = "toggle",
    default = true,
  },
  {
    label = "Handle PDF Files",
    description = "Open .pdf files inside DocLens Exact Layout viewer as well.",
    path = "handle_pdf",
    type = "toggle",
    default = true,
  },
  {
    label = "Handle Presentations (.pptx / .ppt / .ppsx / .odp)",
    description = "Open PowerPoint and ODP slide decks inside dual-mode DocLens tabs.",
    path = "handle_presentations",
    type = "toggle",
    default = true,
  },
}

local mod = {
  open = open_document,
  resolve_open_mode = resolve_open_mode,
  open_as_raw_text = host_compat.open_raw_file,
  clear_cache = function() return exact_backend_mod().clear_cache() end,
}
setmetatable(mod, {
  __index = function(t, k)
    if k == "View" then
      local V = doclens_view()
      rawset(t, "View", V)
      return V
    end
    return nil
  end,
})
return mod
