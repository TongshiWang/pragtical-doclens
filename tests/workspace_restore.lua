-- Run with Pragtical's CLI from an isolated portable install with DocLens enabled:
-- Set DOCLENS_TEST_USERDIR to the absolute path of that install's disposable user directory.
--   pragtical.exe run tests/workspace_restore.lua
-- Fixtures and workspace snapshots are written only under the supplied test USERDIR.
io.stdout:setvbuf("no")
local core = require "core"
local common = require "core.common"
local storage = require "core.storage"
local DocView = require "core.docview"
local DocLensView = require "plugins.doclens.view"
local backend = require "plugins.doclens.exact_backend"
local workspace = require "plugins.workspace"

local function run()
  -- Refuse to run against a normal installation, even if called by mistake.
  assert(os.getenv("DOCLENS_TEST_USERDIR") == USERDIR, "set DOCLENS_TEST_USERDIR to a disposable USERDIR")
  local project = USERDIR .. PATHSEP .. "workspace-restore-fixtures"
  assert(common.mkdirp(project))
  core.set_project(project)
  core.window = renwindow.create("", 1200, 760, 0, 0)
  core.root_view.size.x, core.root_view.size.y = core.window:get_size()
  core.root_view:update()
  local function path(name) return project .. PATHSEP .. name end
  local function fixture(name, text)
    local f = assert(io.open(path(name), "wb")); f:write(text); f:close()
    return path(name)
  end
  local function workspace_upvalue(fn, name)
    for i = 1, 100 do
      local key, value = debug.getupvalue(fn, i)
      if key == name then return value end
      if not key then break end
    end
    error("This test requires workspace with " .. name)
  end
  local load_node = workspace_upvalue(workspace.load_session, "load_node")
  local load_view = workspace_upvalue(load_node, "load_view")
  local save_workspace = workspace_upvalue(workspace.save_session, "save_workspace")
  local save_node = workspace_upvalue(workspace_upvalue(save_workspace, "snapshot"), "save_node")
  local Node = require "core.node"
  local checks, failures = 0, 0
  local function check(label, f)
    checks = checks + 1
    local ok, msg = pcall(f)
    if not ok then failures = failures + 1 end
    print(ok and "PASS:" or "FAIL:", label, msg or "")
  end
  local function record(name, inline)
    return { module = "core.docview", state = {
      filename = name, selection = { 1, 1, 1, 1 }, scroll = { x = 0, y = 0 }, text = inline or false,
    } }
  end
  for _, suffix in ipairs({"docx", "DOCX", "pptx", "pdf"}) do
    check("dirty round trip ." .. suffix, function()
      local name = "dirty-" .. suffix .. "." .. suffix
      fixture(name, "original disk contents\n")
      local entry = record(name)
      local draft = "unsaved " .. suffix .. "\nsecond line\n"
      entry.unsaved = { text = draft, encoding = "UTF-8", bom = false, crlf = false }
      local v = assert(load_view(entry))
      assert(v:is(DocView) and v.doc:is_dirty(), "draft was not restored as a dirty DocView")
      assert(v.doc:get_text(1, 1, math.huge, math.huge) == draft)
      local node = Node(); node:add_view(v)
      assert(storage.save("ws-restore-test", "round-trip", save_node(node)))
      local saved = assert(storage.load("ws-restore-test", "round-trip")).views[1]
      assert(saved.unsaved and saved.unsaved.text == draft)
      core.docs = {}
      local back = assert(load_view(saved))
      assert(back:is(DocView) and back.doc:is_dirty())
      assert(back.doc:get_text(1, 1, math.huge, math.huge) == draft)
      return #draft .. " bytes, dirty after second restore"
    end)
  end
  check("inline and legacy inline buffers bypass rescue", function()
    fixture("inline.docx", "disk\n")
    assert(load_view(record("inline.docx", "inline text\n")):is(DocView))
    assert(load_view({ type = "doc", filename = "inline.docx", selection = {1,1,1,1},
      scroll = {x=0,y=0}, text = "legacy inline text\n" }):is(DocView))
  end)
  check("external DocView.from_state bypasses rescue", function()
    assert(DocView.from_state(record("inline.docx").state):is(DocView))
  end)
  check("similarly named non-host workspace does not rescue", function()
    local f = assert(load("local DocView, t = ...; local v = DocView.from_state(t.state); return v", "@other/plugins/workspace.lua"))
    assert(f(DocView, record("inline.docx")):is(DocView))
  end)
  for _, suffix in ipairs({ "docx", "pptx" }) do
    check("clean legacy ." .. suffix .. " stays lazy", function()
      local name = "clean." .. suffix
      fixture(name, "PK\003\004fixture")
      local v = assert(load_view(record(name)))
      assert(v:is(DocLensView) and v.deferred_load and not v.loading and v.signature == nil)
    end)
  end
  local docx = fixture("scroll.docx", "fixture")
  local pdf = fixture("scroll.pdf", "%PDF-1.7\n")
  local function view(name, mode, y)
    local v = assert(DocLensView.from_state({path = name, mode = mode, scroll_y = y, zoom_mode = "fixed", zoom_scale = 1.3, show_revisions = true}))
    v.size.x, v.size.y = 1000, 740
    return v
  end
  check("inactive serialization", function()
    local node = Node()
    node:add_view(view(docx, "reading", 411)); node:add_view(view(docx, "exact", 888))
    local snapshot = save_node(node)
    for i, expected in ipairs({ {"reading",411}, {"exact",888} }) do
      local s = snapshot.views[i].state
      assert(s.mode == expected[1] and s.scroll_y == expected[2] and s.path == docx)
      assert(s.zoom_mode == "fixed" and s.zoom_scale == 1.3 and s.show_revisions)
      assert(node.views[i].deferred_load and node.views[i].signature == nil)
    end
    return "411/888; path, mode, zoom and revisions"
  end)
  local function exact_scroll(name, y, wheel)
    local v = view(name, "exact", y)
    local callback
    local real = backend.prepare_pdf
    backend.prepare_pdf = function(_, _, cb) callback = cb; return {} end
    v.dispatch_viewport_render = function() end
    local ok, err = pcall(v.update, v)
    backend.prepare_pdf = real
    assert(ok, err)
    assert(callback and v.loading and v:get_state().scroll_y == y, "scroll lost before page metadata")
    v:update()
    callback({page_count = 20})
    assert(v:get_state().scroll_y == y, "scroll lost at page metadata")
    local expected = y
    if wheel then
      v:on_mouse_wheel(-1,0)
      expected = v.scroll.to.y
    end
    v:update(); v:update()
    assert(v.exact_ready and v.scroll.to.y == expected and (not wheel or expected ~= y), "final scroll: "..v.scroll.to.y)
    return "scroll_y=" .. expected
  end
  check("Exact async 888", function() return exact_scroll(docx, 888) end)
  check("PDF async 4545", function() return exact_scroll(pdf, 4545) end)
  check("Exact async 4545 (delivery session offset)", function() return exact_scroll(docx, 4545) end)
  check("user wheel wins before pending scroll is applied", function() return exact_scroll(docx, 888, true) end)
  check("Reading serialization while Markdown is first mounted", function()
    local v = view(docx,"reading",424)
    v.load_current_mode = function(self) self.loading = true end
    v:ensure_loaded()
    v:attach_markdown(string.rep("A paragraph with content.\n\n",300),project)
    assert(v.md_view.scroll.to.y == 0 and v:get_state().scroll_y == 424, "mounted Markdown zero replaced pending scroll")
    v.loading = false
    v.reading_ready = true
    for _ = 1, 100 do
      v:update()
      if v.md_view.scroll.to.y == 424 then break end
    end
    assert(v.md_view.scroll.to.y == 424, "reading scroll was not applied")
    return "saved 424 before layout; applied 424 after layout"
  end)
  check("Reading retry does not replace pending workspace scroll with zero", function()
    local v = view(docx, "reading", 372)
    v.load_current_mode = function(self) self.loading = true end
    v:ensure_loaded()
    local md = string.rep("A paragraph with content.\n\n",300)
    v:attach_markdown(md, project)
    v.reading_ready = true
    v:reload()
    assert(v:get_state().scroll_y == 372)
    v:attach_markdown(md, project)
    v.loading = false; v.reading_ready = true
    for _ = 1, 100 do
      v:update()
      if v.md_view.scroll.to.y == 372 then break end
    end
    assert(v.md_view.scroll.to.y == 372)
    return "saved and applied 372 after retry"
  end)
  check("synchronous error is displayed and explicit retry is idempotent", function()
    local v = view(docx, "reading", 321)
    local attempts = 0
    v.load_current_mode = function(self)
      attempts = attempts + 1
      if attempts == 1 then error("injected synchronous error") end
      self.loading = true
    end
    assert(pcall(v.ensure_loaded, v), "ensure_loaded leaked loader error")
    assert(v:get_load_state() == "failed" and v.error_message:find("injected synchronous error",1,true))
    assert(v:get_state().scroll_y == 321)
    v:ensure_loaded(); assert(attempts == 1)
    v:reload(); assert(v:get_load_state() == "loading" and not v.error_message)
    v:ensure_loaded(); assert(attempts == 2)
    v.loading = false; v.reading_ready = true
    v:ensure_loaded(); assert(attempts == 2 and v:get_load_state() == "ready")
  end)
  print(string.format("EDGE_SUMMARY: checks=%d failures=%d", checks, failures))
  return failures == 0
end

local ok, result = xpcall(run, debug.traceback)
if not ok then print(result) end
os.exit(ok and result and 0 or 1)
