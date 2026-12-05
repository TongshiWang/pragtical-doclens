-- Launched by fullscreen_gui.ps1 from a fresh portable Windows installation.
assert(os.getenv("DOCLENS_TEST_USERDIR") == USERDIR, "refusing non-test USERDIR")
local core = require "core"
local config = require "core.config"
local View = require "core.view"
local log = assert(io.open(USERDIR .. "/fullscreen-result.txt", "w"))
log:setvbuf("no")
local ffi = require "ffi"
ffi.cdef [[
typedef struct { long left, top, right, bottom; } DLF_RECT;
typedef struct { unsigned long size; DLF_RECT monitor, work; unsigned long flags; } DLF_MONITOR;
void *GetForegroundWindow(void);
unsigned long GetWindowThreadProcessId(void *, unsigned long *);
unsigned long GetCurrentProcessId(void);
unsigned long GetCurrentThreadId(void);
void *OpenProcess(unsigned long, int, unsigned long);
int QueryFullProcessImageNameA(void *, unsigned long, char *, unsigned long *);
int CloseHandle(void *);
int AttachThreadInput(unsigned long, unsigned long, int);
int EnumWindows(int (*)(void *, intptr_t), intptr_t);
int IsWindowVisible(void *);
int GetWindowRect(void *, DLF_RECT *);
void *MonitorFromWindow(void *, unsigned long);
int GetMonitorInfoA(void *, DLF_MONITOR *);
void *CreateWindowExA(unsigned long, const char *, const char *, unsigned long,
  int, int, int, int, void *, void *, void *, void *);
int SetForegroundWindow(void *);
int DestroyWindow(void *);
]]
local win32 = ffi.load("user32")
local focus_window

local function note(...)
  local pieces = {...}
  for i = 1, #pieces do pieces[i] = tostring(pieces[i]) end
  log:write(table.concat(pieces, " "), "\n")
end

local function until_true(label, check, diagnostic)
  local deadline = system.get_time() + 4
  repeat
    if check() then return end
    core.redraw = true
    coroutine.yield(0.02)
  until system.get_time() >= deadline
  error("timed out: " .. label .. (diagnostic and (" (" .. diagnostic() .. ")") or ""), 2)
end

local function rect(window)
  return table.concat({ system.get_window_size(window) }, ",")
end

local function geometry(view)
  return table.concat({ view.position.x, view.position.y, view.size.x, view.size.y }, ",")
end

local function owned_window()
  local hwnd
  local pid = ffi.new("unsigned long[1]")
  local enum = ffi.cast("int (*)(void *, intptr_t)", function(candidate)
    win32.GetWindowThreadProcessId(candidate, pid)
    if pid[0] == ffi.C.GetCurrentProcessId() and win32.IsWindowVisible(candidate) ~= 0 then
      hwnd = candidate
      return 0
    end
    return 1
  end)
  win32.EnumWindows(enum, 0)
  enum:free()
  return hwnd
end

local function focus_owned_window(hwnd)
  if win32.SetForegroundWindow(hwnd) ~= 0 then return end
  -- A background runner may be denied Windows foreground access. Borrow the
  -- input queue only from known shells/test harnesses, never a user's editor
  -- or Office process. The only window activated is the disposable HWND.
  local pid = ffi.new("unsigned long[1]")
  local thread = win32.GetWindowThreadProcessId(win32.GetForegroundWindow(), pid)
  local current = ffi.C.GetCurrentThreadId()
  if thread == 0 or thread == current then return end
  local handle = ffi.C.OpenProcess(0x1000, 0, pid[0]) -- PROCESS_QUERY_LIMITED_INFORMATION
  if handle == nil then return end
  local path, len = ffi.new("char[1024]"), ffi.new("unsigned long[1]", 1024)
  local ok = ffi.C.QueryFullProcessImageNameA(handle, 0, path, len) ~= 0
  ffi.C.CloseHandle(handle)
  if not ok then return end
  local name = ffi.string(path, len[0]):lower():match("[^\\]+$")
  local allowed = { ["explorer.exe"]=true, ["windowsterminal.exe"]=true, ["cmd.exe"]=true,
    ["powershell.exe"]=true, ["deepseek harness.exe"]=true, ["paseo.exe"]=true }
  if allowed[name] and win32.AttachThreadInput(current, thread, 1) ~= 0 then
    win32.SetForegroundWindow(hwnd)
    win32.AttachThreadInput(current, thread, 0)
  end
end

local function run()
  local ok, fullscreen = pcall(require, "plugins.doclens.fullscreen")
  assert(ok, "fullscreen module missing: " .. tostring(fullscreen))
  local DocLensView = require "plugins.doclens.view"
  fullscreen.install()
  fullscreen.install() -- idempotent
  local root, window = core.root_view, core.window
  local hwnd
  until_true("disposable window is visible", function() hwnd = owned_window(); return hwnd ~= nil end)
  system.raise_window(window)
  until_true("GUI focused", function()
    if system.window_has_focus(window) and win32.GetForegroundWindow() == hwnd then return true end
    focus_owned_window(hwnd)
  end)

  local function assert_native_fullscreen()
    assert(system.get_window_mode(window) == "fullscreen", "SDL must report native fullscreen")
    local bounds, monitor = ffi.new("DLF_RECT[1]"), ffi.new("DLF_MONITOR[1]")
    monitor[0].size = ffi.sizeof("DLF_MONITOR")
    assert(win32.GetWindowRect(hwnd, bounds) ~= 0)
    assert(win32.GetMonitorInfoA(win32.MonitorFromWindow(hwnd, 2), monitor) ~= 0)
    for _, side in ipairs({"left", "top", "right", "bottom"}) do
      assert(bounds[0][side] == monitor[0].monitor[side], "Win32 bounds differ from monitor at " .. side)
    end
    note("native fullscreen:", rect(window))
  end

  system.set_window_mode(window, "normal")
  system.set_window_size(window, 680, 470, 91, 113)
  local normal_rect = rect(window)
  note("original normal:", normal_rect)
  local tree = root.root_node
  local pane = root:get_active_node_default()
  local view = DocLensView(USERDIR .. "/synthetic.docx", {defer_load = true, mode = "exact"})
  view.deferred_load, view.exact_ready = false, true
  local page = { index = 1, orig_w = 794, orig_h = 1800 }
  view.exact_pages, view.exact_pages_map = {page}, {page}
  -- Exercise real page layout/drawing without permitting a synthetic document to
  -- invoke any converter, renderer worker, or external office process.
  function view:schedule_viewport_render() end
  function view:start_current_mode() end
  local text_input, ime_input, touches
  function view:on_text_input(s) text_input = s end
  function view:on_ime_text_editing(s) ime_input = s end
  function view:on_touch_moved() touches = (touches or 0) + 1 end
  pane:add_view(view)
  local other = View()
  local other_draws = 0
  function other:draw() other_draws = other_draws + 1 end
  pane:split("right", other)
  local other_pane = assert(tree:get_node_for_view(other))
  pane = assert(tree:get_node_for_view(view))
  pane:set_active_view(view)
  local split_parent = pane:get_parent_node(tree)
  local divider = split_parent.divider
  local pane_views, other_views = pane.views, other_pane.views
  local hidden_tabs, borderless = config.hide_tabs, config.borderless
  -- The host animates split and auxiliary panes after switching/resizing.
  -- Capture the *settled* embedded layout, not an intermediate SDL frame.
  local last_layout, stable_since
  until_true("settled initial exact layout", function()
    if not page.target_w or view.size.x <= 50 then return false end
    local layout = geometry(view) .. ":" .. tostring(page.target_w)
    local now = system.get_time()
    if layout ~= last_layout then last_layout, stable_since = layout, now end
    return now - stable_since >= 0.25
  end)
  local pane_rect, pane_page_w = geometry(view), page.target_w
  local function assert_tree()
    assert(root.root_node == tree and tree:get_node_for_view(view) == pane
      and tree:get_node_for_view(other) == other_pane and pane.views == pane_views
      and other_pane.views == other_views and split_parent.divider == divider)
    assert(config.hide_tabs == hidden_tabs and config.borderless == borderless)
  end

  assert(fullscreen.toggle(view))
  assert(fullscreen.is_active(view))
  until_true("full viewport", function()
    return geometry(view) == geometry(root) and page.target_w > pane_page_w and root.size.x > 680
  end)
  assert_native_fullscreen()
  assert_tree()
  note("fit page width:", pane_page_w, "->", page.target_w)
  local first_draw = other_draws
  coroutine.yield(0.1)
  assert(other_draws == first_draw, "hidden editor panes must not draw")
  local bx, by, bw, bh = view:get_content_bounds()
  -- The far edge was another split before fullscreen. Events there must go to
  -- DocLens, not tabs, another pane, or the title bar.
  local x, y = bx + bw - 48, by + bh / 2
  root:on_mouse_moved(x, y, 0, 0)
  root:on_mouse_pressed("middle", x, y, 1)
  root:on_mouse_moved(x, y - 60, 0, -60)
  assert(view._pan_button == "middle" and view.scroll.y > 0 and root.grab.view == view)
  root:on_mouse_released("middle", x, y - 60)
  assert(not view._pan_button and not root.grab)
  local before_wheel = view.scroll.to.y
  root:on_mouse_wheel(-1, 0)
  assert(view.scroll.to.y > before_wheel)
  root:on_touch_pressed(x, y, 1)
  root:on_touch_moved(x, y - 30, 0, -30, 1)
  root:on_touch_released(x, y, 1)
  assert(touches == 1 and not root.touched_view)
  core.on_event("textinput", "abc")
  core.on_event("textediting", "def", 0, 0)
  assert(text_input == "abc" and ime_input == "def" and core.active_view == view)
  core.on_event("textediting", "", 0, 0)

  assert(fullscreen.leave(view))
  assert(not fullscreen.leave(view) and not fullscreen.is_active(view))
  until_true("original window / pane exact layout", function()
    return rect(window) == normal_rect and geometry(view) == pane_rect and page.target_w == pane_page_w
  end, function()
    return ("window %s -> %s, pane %s -> %s, page width %s -> %s"):format(
      normal_rect, rect(window), pane_rect, geometry(view), pane_page_w, page.target_w)
  end)
  assert(system.get_window_mode(window) == "normal")
  assert_tree()
  note("restored normal:", rect(window))

  local function click_toolbar(id)
    view:build_toolbar_buttons()
    for _, btn in ipairs(view.toolbar_buttons) do
      if btn.id == id then
        local x, y = btn.x + btn.w / 2, btn.y + btn.h / 2
        root:on_mouse_moved(x, y, 0, 0)
        root:on_mouse_pressed("left", x, y, 1)
        root:on_mouse_released("left", x, y)
        return
      end
    end
    error("No toolbar button: " .. id)
  end
  local function restored(label)
    assert(not view:is_fullscreen())
    until_true(label, function()
      return system.get_window_mode(window) == "normal" and rect(window) == normal_rect and geometry(view) == pane_rect
    end)
    assert_tree()
    note("restored", label, rect(window))
  end
  click_toolbar("fullscreen")
  assert_native_fullscreen()
  click_toolbar("fullscreen")
  restored("toolbar button")

  click_toolbar("fullscreen")
  core.on_event("keypressed", "left ctrl", false)
  core.on_event("keypressed", "f", false)
  core.on_event("keyreleased", "left ctrl")
  assert(view.exact_text and view.exact_text.find.open, "search bar did not open")
  core.on_event("keypressed", "escape", false)
  assert(not view.exact_text.find.open and view:is_fullscreen(), "first Esc must only dismiss search")
  core.on_event("keypressed", "escape", false)
  restored("Esc / search priority")

  click_toolbar("fullscreen")
  click_toolbar("reading")
  assert(view.mode == "reading")
  restored("Reading Mode")
  view:set_mode("exact")

  system.set_window_mode(window, "maximized")
  until_true("maximized native window", function() return system.get_window_mode(window) == "maximized" end)
  local maximized_rect = rect(window)
  assert(fullscreen.toggle(view))
  assert_native_fullscreen()
  other_pane:set_active_view(other)
  assert(not fullscreen.is_active(view), "an accepted active-view switch must leave immediately")
  until_true("maximized restored", function()
    return system.get_window_mode(window) == "maximized" and rect(window) == maximized_rect
  end)
  note("restored maximized:", rect(window))
  assert_tree()
  system.set_window_mode(window, "normal")
  until_true("unmaximized restore rect preserved", function()
    return system.get_window_mode(window) == "normal" and rect(window) == normal_rect
  end)

  pane:set_active_view(view)
  system.set_window_mode(window, "fullscreen")
  until_true("editor already fullscreen", function() return system.get_window_mode(window) == "fullscreen" end)
  local editor_full_rect = rect(window)
  assert(fullscreen.toggle(view) and fullscreen.toggle(view))
  assert(not fullscreen.is_active(view) and rect(window) == editor_full_rect)
  assert_native_fullscreen()
  system.set_window_mode(window, "normal")
  system.set_window_size(window, 680, 470, 91, 113)
  until_true("windowed focus", function() return system.window_has_focus(window) end)

  assert(fullscreen.toggle(view))
  until_true("focus case geometry", function() return geometry(view) == geometry(root) and root.size.x > 680 end)
  bx, by = view:get_content_bounds()
  root:on_mouse_pressed("middle", bx + 60, by + 80, 1)
  assert(view._pan_button)
  local lost_events = 0
  local on_event = core.on_event
  function core.on_event(event, ...)
    if event == "focuslost" then lost_events = lost_events + 1 end
    return on_event(event, ...)
  end
  -- Real focus loss to a temporary same-process Win32 window; don't activate any
  -- user's application or synthesize a focuslost event into the editor.
  focus_window = win32.CreateWindowExA(0, "STATIC", "DocLens disposable focus target",
    0x10CF0000, 40, 40, 300, 200, nil, nil, nil, nil)
  assert(focus_window ~= nil, "failed to create disposable focus target")
  win32.SetForegroundWindow(focus_window)
  until_true("real focus loss leaves presentation", function()
    return lost_events > 0 and not fullscreen.is_active(view) and not system.window_has_focus(window)
  end)
  assert(not view._pan_button and not root.grab and not root.touched_view)
  assert(system.get_window_mode(window) == "normal" and rect(window) == normal_rect)
  note("real Windows focuslost:", lost_events, "restored", rect(window))
  win32.DestroyWindow(focus_window)
  focus_window = nil
  system.raise_window(window)
  until_true("refocus leaves presentation off", function() return system.window_has_focus(window) end)
  assert(not fullscreen.is_active(view))
  assert_tree()

  assert(view:toggle_fullscreen())
  local close_called = false
  view:try_close(function() close_called = true end)
  assert(close_called and view._disposed)
  restored("try_close")

  -- Exercise the actual registered shutdown hook, but use a callback rather
  -- than tearing down this process before its result can be recorded.
  local exit_view = DocLensView(USERDIR .. "/exit.pdf", {defer_load = true})
  exit_view.deferred_load, exit_view.exact_ready = false, true
  function exit_view:schedule_viewport_render() end
  pane:add_view(exit_view)
  assert(exit_view:toggle_fullscreen())
  local exit_called = false
  core.exit(function()
    assert(exit_view._disposed and not fullscreen.is_active())
    assert(system.get_window_mode(window) == "normal" and rect(window) == normal_rect)
    exit_called = true
  end, true)
  assert(exit_called and root.root_node == tree and split_parent.divider == divider)
  note("restored on_exit", rect(window))
end

core.add_background_thread(function()
  local ok, err = xpcall(run, debug.traceback)
  if focus_window ~= nil then win32.DestroyWindow(focus_window) end
  if ok then note("PASS fullscreen GUI") else note("FAIL", err) end
  log:close()
  core.quit(true, ok and 0 or 1)
end)
