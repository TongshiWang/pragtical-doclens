-- mod-version:3
local core = require "core"
local common = require "core.common"
local RootView = require "core.rootview"
local DocView = require "core.docview"

local compat = {}
compat._installed = false

local bypass_doclens_open = false
local orig_core_open_file = nil
local orig_core_open_doc = nil
local orig_rootview_open_doc = nil
local orig_docview_from_state = nil
local orig_core_exit = nil
local shutdown_hooks = {}

local function source_key(path)
  local norm = common.normalize_path(path)
  if PLATFORM == "Windows" then
    local ok, lower = pcall(string.ulower, norm)
    return ok and lower or norm:lower()
  end
  return norm
end

-- Only inspect restore frames from paths the host actually searches for workspace.
local function is_workspace_caller(src)
  if type(src) ~= "string" or src:sub(1, 1) ~= "@" then return false end
  local path = source_key(src:sub(2))
  for _, root in ipairs({ DATADIR, USERDIR }) do
    if path == source_key(root .. "/plugins/workspace.lua")
       or path == source_key(root .. "/plugins/workspace/init.lua") then
      return true
    end
  end
  return false
end

local function has_inline_text(record)
  return record.text ~= nil and record.text ~= false
end

---Normalize a debug.getinfo().source path and verify whether a core.open_doc()
---caller is an allowed host integration point rather than an unrelated plugin.
---@param src? string
---@return boolean allowed
---@return '"os"'|'"internal"'|nil source_tag
function compat.is_allowed_open_doc_caller(src)
  if type(src) ~= "string" or src:sub(1, 1) ~= "@" then
    return false, nil
  end
  local norm = src:sub(2):gsub("\\", "/"):lower()
  if norm:match("/plugins/ipc%.lua$") or norm:match("/plugins/ipc/init%.lua$")
     or norm == "plugins/ipc.lua" or norm == "plugins/ipc/init.lua"
  then
    return true, "os"
  end
  if norm:match("/plugins/treeview%.lua$") or norm:match("/plugins/treeview/init%.lua$")
     or norm == "plugins/treeview.lua" or norm == "plugins/treeview/init.lua"
  then
    return true, "internal"
  end
  return false, nil
end

---Register a callback to run cleanly right before Pragtical exits or restarts.
---@param fn fun()
function compat.register_shutdown(fn)
  if type(fn) ~= "function" then return end
  for _, existing in ipairs(shutdown_hooks) do
    if existing == fn then return end
  end
  shutdown_hooks[#shutdown_hooks + 1] = fn
end

---Open a file directly through Pragtical's native text/media pipeline, bypassing DocLens.
---@param path string
---@return any
function compat.open_raw_file(path)
  if not orig_core_open_file then
    return core.open_file(path)
  end
  bypass_doclens_open = true
  local ok, res = pcall(orig_core_open_file, path)
  bypass_doclens_open = false
  if not ok then error(res) end
  return res
end

---Install guarded host hooks cleanly (idempotent).
---@param opts { is_enabled: fun():boolean, is_supported: fun(path:string):boolean, open_document: fun(path:string, opts:table):any, from_state?: fun(state:table):any, consume_cli_os_flag?: fun(path:string):boolean, to_abs_normalized?: fun(path:string):string }
function compat.install(opts)
  if compat._installed then
    return compat
  end
  compat._installed = true

  orig_core_open_file = core.open_file
  function core.open_file(filename)
    if not bypass_doclens_open and opts.is_enabled() and type(filename) == "string"
       and opts.is_supported(filename)
    then
      local is_cli_os = opts.consume_cli_os_flag and opts.consume_cli_os_flag(filename)
      local ok, view = pcall(opts.open_document, filename, {
        source = is_cli_os and "os" or "internal",
      })
      if ok and view then
        return view
      end
      if not ok then
        core.error("DocLens open_file failed, falling back to core handler: %s", tostring(view))
      end
    end
    return orig_core_open_file(filename)
  end

  -- Only return a redirect sentinel when core.open_doc() is called from known
  -- single-instance IPC / TreeView dispatch paths that immediately pass the result
  -- into RootView:open_doc(...). Unrelated plugins always receive a standard Doc.
  orig_core_open_doc = core.open_doc
  function core.open_doc(filename)
    if not bypass_doclens_open and opts.is_enabled() and type(filename) == "string"
       and opts.is_supported(filename)
    then
      local info = debug.getinfo(2, "S")
      local allowed, open_source = compat.is_allowed_open_doc_caller(info and info.source)
      if allowed then
        local abs = opts.to_abs_normalized and opts.to_abs_normalized(filename) or filename
        return {
          __doclens_redirect = true,
          abs_filename = abs,
          source = open_source or "internal",
        }
      end
    end
    return orig_core_open_doc(filename)
  end

  orig_rootview_open_doc = RootView.open_doc
  function RootView:open_doc(doc)
    if type(doc) == "table" and doc.__doclens_redirect then
      if opts.is_enabled() then
        local ok, view = pcall(opts.open_document, doc.abs_filename, {
          source = doc.source or "os",
        })
        if ok and view then
          return view
        end
        if not ok then
          core.error("DocLens RootView:open_doc redirect failed, falling back: %s", tostring(view))
        end
      end
      return orig_rootview_open_doc(self, orig_core_open_doc(doc.abs_filename))
    end
    return orig_rootview_open_doc(self, doc)
  end

  if type(opts.from_state) == "function" then
    orig_docview_from_state = DocView.from_state
    function DocView.from_state(state)
      if not bypass_doclens_open and opts.is_enabled()
         and type(state) == "table" and type(state.filename) == "string" and state.filename ~= ""
         and not has_inline_text(state) and state.unsaved == nil and not state.dirty
         and opts.is_supported(state.filename)
      then
        local info = debug.getinfo(2, "S")
        if debug.getlocal and is_workspace_caller(info and info.source) then
          -- Workspace passes only t.state here and reapplies t.unsaved *after* this
          -- call, conditional on view.doc. Fail closed on unknown host layouts,
          -- stripped debug info, or any record carrying unsaved content.
          local record
          for i = 1, math.huge do
            local name, value = debug.getlocal(2, i)
            if not name then break end
            if name == "t" and type(value) == "table" and value.state == state
               and value.module == "core.docview" then
              record = value
              break
            end
          end
          if record and record.unsaved == nil and not has_inline_text(record) and not record.dirty then
            local abs = opts.to_abs_normalized and opts.to_abs_normalized(state.filename) or state.filename
            local fi = system.get_file_info(abs)
            if fi and fi.type == "file" then
              local ok, view = pcall(opts.from_state, { path = abs, mode = "reading" })
              if ok and view then return view end
            end
          end
        end
      end
      return orig_docview_from_state(state)
    end
  end

  orig_core_exit = core.exit
  function core.exit(quit_fn, force)
    if force then
      for _, fn in ipairs(shutdown_hooks) do
        pcall(fn)
      end
    end
    return orig_core_exit(quit_fn, force)
  end

  return compat
end

return compat
