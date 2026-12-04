-- mod-version:3
local core = require "core"
local Node = require "core.node"
local RootView = require "core.rootview"

local fullscreen = {}
local session, installed

local function bounds(view)
  return { view.position.x, view.position.y, view.size.x, view.size.y }
end

local function set_bounds(view, x, y, w, h)
  view.position.x, view.position.y = x, y
  view.size.x, view.size.y = w, h
end

local function layout_exact(view)
  if view.on_fullscreen_geometry_changed then
    return view:on_fullscreen_geometry_changed()
  end
  if view.mode ~= "exact" or not view.exact_ready or #view.exact_pages == 0 then return end
  view._last_exact_layout_w, view._last_exact_layout_h = view.size.x, view.size.y
  view:layout_exact_pages()
  view:update_scrollbar()
  view:update_current_page()
  view:schedule_viewport_render(false)
end

local function owner(root)
  if session and session.root == root then return session.view end
end

local function eligible(state)
  local view = state.view
  return core.active_view == view and view.mode == "exact" and not view._disposed
    and state.root.root_node:get_node_for_view(view) ~= nil
end

local function fit(state)
  local x, y = state.root.position.x, state.root.position.y
  local w, h = state.window:get_size()
  set_bounds(state.view, x, y, w, h)
  local old = state.overlay_bounds
  if not old or old[1] ~= x or old[2] ~= y or old[3] ~= w or old[4] ~= h then
    state.overlay_bounds = { x, y, w, h }
    layout_exact(state.view)
    core.redraw = true
  end
end

function fullscreen.is_active(view)
  return session ~= nil and (view == nil or view == session.view)
end

function fullscreen.leave(view)
  if not fullscreen.is_active(view) then return false end
  local state = session
  session = nil
  local root, window = state.root, state.window
  view = state.view
  root:cancel_mouse_capture()
  root:set_hovered_view(nil)

  -- A fullscreen window that DocLens did not create belongs to the editor.
  if state.mode ~= "fullscreen" and core.window == window then
    system.set_window_mode(window, state.mode)
    if state.mode == "normal" then
      system.set_window_size(window, table.unpack(state.window_rect))
    end
    core.update_window_state()
    core.configure_borderless_window()
  end

  -- An inactive tab is not positioned by the host's layout pass. Restore its
  -- embedded bounds first; an active tab gets the freshly computed pane bounds.
  set_bounds(view, table.unpack(state.embedded_bounds))
  if core.root_view == root and core.window == window then
    root.size.x, root.size.y = window:get_size()
    Node.copy_position_and_size(root.root_node, root)
    root.root_node:update_layout()
  end
  layout_exact(view)
  core.request_cursor("arrow")
  core.redraw = true
  return true
end

function fullscreen.toggle(view)
  if fullscreen.is_active(view) then return fullscreen.leave(view) end
  local root, window = core.root_view, core.window
  if not view or not root or not window then return false end
  local state = { view = view, root = root, window = window }
  if not eligible(state) then return false end
  fullscreen.install()
  if session then fullscreen.leave() end
  state.mode = system.get_window_mode(window)
  if state.mode == "minimized" then return false end
  state.window_rect = { system.get_window_size(window) }
  state.embedded_bounds = bounds(view)
  root:cancel_mouse_capture()
  root:set_hovered_view(nil)
  if state.mode ~= "fullscreen" then
    system.set_window_mode(window, "fullscreen")
    core.update_window_state()
    core.configure_borderless_window()
  end
  session = state
  fit(state)
  return true
end

function fullscreen.install()
  if installed then return end
  installed = true

  local set_active_view = core.set_active_view
  function core.set_active_view(...)
    set_active_view(...)
    -- The host can decline focus because of an existing modal. Exit only if
    -- the requested change actually moved focus away from the DocLens tab.
    if session and core.active_view ~= session.view then fullscreen.leave() end
  end

  local on_event = core.on_event
  function core.on_event(event, ...)
    if session and (event == "enteringbackground" or event == "enteredbackground") then fullscreen.leave() end
    return on_event(event, ...)
  end

  local update = RootView.update
  function RootView:update(...)
    if owner(self) then
      if not eligible(session) or not system.window_has_focus(session.window) then
        fullscreen.leave()
      else
        fit(session)
      end
    end
    update(self, ...)
    -- The normal node tree remains in place and updates once, including our
    -- tab. Reapply the overlay bounds overwritten by Node:update_layout().
    if owner(self) then fit(session) end
  end

  local draw = RootView.draw
  function RootView:draw(...)
    local view = owner(self)
    if not view then return draw(self, ...) end
    core.push_clip_rect(view.position.x, view.position.y, view.size.x, view.size.y)
    view:draw()
    while #self.deferred_draws > 0 do
      local entry = table.remove(self.deferred_draws)
      entry.fn(table.unpack(entry))
    end
    core.pop_clip_rect()
    if core.cursor_change_req then
      system.set_cursor(core.cursor_change_req)
      core.cursor_change_req = nil
    end
  end

  local focus_lost = RootView.on_focus_lost
  function RootView:on_focus_lost(...)
    if owner(self) then fullscreen.leave() end
    return focus_lost(self, ...)
  end

  local mouse_pressed = RootView.on_mouse_pressed
  function RootView:on_mouse_pressed(button, x, y, clicks)
    local view = owner(self)
    if not view then return mouse_pressed(self, button, x, y, clicks) end
    if self.grab then self:on_mouse_released(self.grab.button, x, y) end
    if owner(self) ~= view then return true end
    self.mouse.x, self.mouse.y = x, y
    self:set_hovered_view(view)
    self:grab_mouse(button, view)
    view:on_mouse_pressed(button, x, y, clicks)
    return true -- never fall through to a hidden split, tab, or editor mouse binding
  end

  local mouse_released = RootView.on_mouse_released
  function RootView:on_mouse_released(button, x, y, ...)
    local view = owner(self)
    if not view then return mouse_released(self, button, x, y, ...) end
    local grab = self.grab
    if grab and grab.button == button then
      view:on_mouse_released(button, x, y, ...)
      if self.grab == grab then self:ungrab_mouse(button) end
    end
  end

  local mouse_moved = RootView.on_mouse_moved
  function RootView:on_mouse_moved(x, y, dx, dy)
    local view = owner(self)
    if not view then return mouse_moved(self, x, y, dx, dy) end
    self.mouse.x, self.mouse.y = x, y
    self:set_hovered_view(view)
    view:on_mouse_moved(x, y, dx, dy)
    if owner(self) == view then core.request_cursor(view.cursor) end
    return true
  end

  local mouse_wheel = RootView.on_mouse_wheel
  function RootView:on_mouse_wheel(...)
    local view = owner(self)
    if not view then return mouse_wheel(self, ...) end
    view:on_mouse_wheel(...)
    return true
  end

  local touch_pressed = RootView.on_touch_pressed
  function RootView:on_touch_pressed(...)
    local view = owner(self)
    if not view then return touch_pressed(self, ...) end
    self.touched_view = view
  end

  local touch_moved = RootView.on_touch_moved
  function RootView:on_touch_moved(...)
    local view = owner(self)
    if not view then return touch_moved(self, ...) end
    if self.touched_view == view then return view:on_touch_moved(...) end
  end

  local key_pressed = RootView.on_key_pressed
  function RootView:on_key_pressed(...)
    local view = owner(self)
    if view then return view:on_key_pressed(...) end
    return key_pressed(self, ...)
  end

  local text_input = RootView.on_text_input
  function RootView:on_text_input(...)
    local view = owner(self)
    if view then return view:on_text_input(...) end
    return text_input(self, ...)
  end

  local ime_editing = RootView.on_ime_text_editing
  function RootView:on_ime_text_editing(...)
    local view = owner(self)
    if view then return view:on_ime_text_editing(...) end
    return ime_editing(self, ...)
  end

  local file_dropped = RootView.on_file_dropped
  function RootView:on_file_dropped(...)
    if owner(self) then fullscreen.leave() end
    return file_dropped(self, ...)
  end
end

return fullscreen
