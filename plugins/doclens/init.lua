-- mod-version:3 -- priority:105
local core = require "core"
local cli = require "core.cli"
local common = require "core.common"
local command = require "core.command"
local config = require "core.config"
local keymap = require "core.keymap"
local storage = require "core.storage"
local style = require "core.style"
local RootView = require "core.rootview"
local StatusView = require "core.statusview"
local MenuView = require "core.menuview"

local DocLensView = require "plugins.doclens.view"
local exact_backend = require "plugins.doclens.exact_backend"

config.plugins.doclens = common.merge({
  enabled = true,
  default_mode = "reading",
  os_open_mode = "default",
  show_revisions = false,
  exact_backend = "auto",
  render_scale = "1.5",
  auto_reload = true,
  handle_pdf = true,
}, config.plugins.doclens)

local cfg = config.plugins.doclens

local function norm_key(path)
  local p = common.normalize_path(path or "")
  return (PLATFORM == "Windows") and p:ulower() or p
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
  local _, ext = DocLensView.is_supported(path, true)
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
    if v:is(DocLensView) and v.path and norm_key(v.path) == target_k then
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
  local view = DocLensView(abs_path, {
    mode = mode,
    show_revisions = cfg.show_revisions == true,
    on_mode_changed = save_last_mode,
  })
  local node = core.root_view:get_active_node_default()
  node:add_view(view)
  core.root_view.root_node:update_layout()
  core.set_active_view(view)
  return view
end

--------------------------------------------------------------------------------
-- Intercept core.open_file & IPC single-instance OS file opens
--------------------------------------------------------------------------------
local bypass_doclens_open = false

local orig_core_open_file = core.open_file
function core.open_file(filename)
  if not bypass_doclens_open and cfg.enabled and DocLensView.is_supported(filename, cfg.handle_pdf) then
    local k = norm_key(filename)
    local abs_k = norm_key(system.absolute_path(filename) or filename)
    local is_cli_os = pending_cli_os_files[k] or pending_cli_os_files[abs_k]
    pending_cli_os_files[k] = nil
    pending_cli_os_files[abs_k] = nil
    return open_document(filename, { source = is_cli_os and "os" or "internal" })
  end
  return orig_core_open_file(filename)
end

-- Redirect single-instance OS "Open With" requests coming through plugins.ipc
-- (ipc calls core.root_view:open_doc(core.open_doc(file)) directly).
local orig_core_open_doc = core.open_doc
function core.open_doc(filename)
  if not bypass_doclens_open and cfg.enabled and type(filename) == "string"
     and DocLensView.is_supported(filename, cfg.handle_pdf)
  then
    return {
      __doclens_redirect = true,
      abs_filename = to_abs_normalized(filename),
      source = "os",
    }
  end
  return orig_core_open_doc(filename)
end

local orig_rootview_open_doc = RootView.open_doc
function RootView:open_doc(doc)
  if type(doc) == "table" and doc.__doclens_redirect then
    return open_document(doc.abs_filename, { source = doc.source or "os" })
  end
  return orig_rootview_open_doc(self, doc)
end

--------------------------------------------------------------------------------
-- Commands, Keybindings, TreeView Context Menu, View Menu & StatusView
--------------------------------------------------------------------------------
local function active_doclens()
  if core.active_view and core.active_view:is(DocLensView) then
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
    if v.path then common.open_in_system(v.path) end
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
    exact_backend.clear_cache()
    core.log("DocLens cache cleared.")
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
         and DocLensView.is_supported(item.abs_filename, false)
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
    predicate = DocLensView,
    name = "doclens:details",
    alignment = StatusView.Item.LEFT,
    get_item = function()
      local v = core.active_view
      if not (v and v:is(DocLensView)) then return {} end
      local mode_label = v.is_pdf and "PDF" or (v.mode == "exact" and "Exact Layout" or "Reading Mode")
      if v.mode == "exact" and v.exact_ready and #v.exact_pages > 0 then
        return {
          style.font, style.accent, mode_label,
          style.text, StatusView.separator,
          string.format("Page %d/%d", v.current_page or 1, #v.exact_pages),
          StatusView.separator,
          v.exact_backend_used or "auto",
        }
      elseif v.mode == "reading" and v.parse_stats then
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
    description = "Open Word (.docx / .doc) documents inside dual-mode DocLens tabs.",
    path = "enabled",
    type = "toggle",
    default = true,
  },
  {
    label = "Default View Mode",
    description = "Choose which mode launches by default when opening a Word document.",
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
    description = "Display tracked changes ({++ins++} / {--del--}), comments, and footnotes in Reading Mode.",
    path = "show_revisions",
    type = "toggle",
    default = false,
  },
  {
    label = "Exact Layout Backend",
    description = "Engine used to render high-fidelity Word layout pages.",
    path = "exact_backend",
    type = "selection",
    default = "auto",
    values = {
      { "Auto (Word -> WPS -> LibreOffice)", "auto" },
      { "Microsoft Word (Local COM)", "word" },
      { "WPS Office (Local COM)", "wps" },
      { "LibreOffice (Cross-Platform)", "libreoffice" },
    },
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
    label = "Auto Reload Modified Documents",
    description = "Automatically refresh preview when the underlying .docx / .doc / .pdf changes on disk.",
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
}

return {
  View = DocLensView,
  open = open_document,
  resolve_open_mode = resolve_open_mode,
  open_as_raw_text = function(path)
    bypass_doclens_open = true
    local ok, res = pcall(orig_core_open_file, path)
    bypass_doclens_open = false
    if not ok then error(res) end
    return res
  end,
  clear_cache = exact_backend.clear_cache,
}
