-- Run via a disposable portable install: pragtical.com run tests/exact_interaction.lua
assert(os.getenv("DOCLENS_TEST_USERDIR") == USERDIR, "disposable DOCLENS_TEST_USERDIR required")
assert(USERDIR:gsub(string.char(92), "/"):find("/doclens%-"), "use a doclens-* temporary directory")
local core = require "core"
local View = require "plugins.doclens.view"
local function near(a, b) assert(math.abs(a - b) <= 2, ("%.2f != %.2f"):format(a, b)) end
local view = View(USERDIR .. PATHSEP .. "layout-test.pdf", {defer_load = true, mode = "exact"})
view.size.x, view.size.y = 680, 610
view.position.x, view.position.y = 11, 17
view.exact_ready, view.deferred_load = true, false
view.exact_pages = {
  {index = 1, orig_w = 612, orig_h = 792}, {index = 2, orig_w = 580, orig_h = 780},
}
view.exact_pages_map = view.exact_pages
view.schedule_viewport_render = function() end
local function finish_zoom(scale)
  view.zoom_mode, view.zoom_scale = "fixed", scale
  view:layout_exact_pages()
end
local checks, failures = 0, 0
local function test(name, fn)
  checks = checks + 1
  local ok, err = pcall(fn)
  print(ok and "PASS" or "FAIL", name, err or "")
  if not ok then failures = failures + 1 end
end
for _, scale in ipairs({2, 3}) do
  test("all page edges reachable at " .. scale * 100 .. "%", function()
    finish_zoom(scale)
    local bx, by, bw, bh = view:get_content_bounds()
    view.scroll.to.x, view.scroll.to.y = 1e6, 1e6
    view:clamp_scroll_position()
    near(view.scroll.to.y, view.exact_content_h - bh)
    near(view.scroll.to.x, view.exact_content_w - bw)
    view.scroll.x, view.scroll.y = view.scroll.to.x, view.scroll.to.y
    for _, page in ipairs(view.exact_pages) do
      local x, _, w = view:exact_page_rect(page)
      assert(x + w <= bx + bw)
    end
    local _, y, _, h = view:exact_page_rect(view.exact_pages[2])
    assert(y + h <= by + bh)
    view.scroll.x, view.scroll.y = 0, 0
    local x0, y0 = view:exact_page_rect(view.exact_pages[1])
    assert(x0 >= bx and y0 >= by)
  end)
end

test("mouse capture pans in both directions and discards restored viewport", function()
  finish_zoom(3)
  local bx, by = view:get_content_bounds()
  for _, input in ipairs({{"middle",false,false}, {"left",true,false}, {"left",false,true}, {"left",false,false}}) do
    view.scroll.x, view.scroll.y, view.scroll.to.x, view.scroll.to.y = 110, 150, 110, 150
    view._restored_scroll_y, view._pan_space, view.exact_hand = 999, input[2], input[3]
    assert(view:on_mouse_pressed(input[1], bx+100, by+100, 1))
    assert(not view._restored_scroll_y)
    view:on_mouse_moved(bx+80, by+65, -20, -35)
    near(view.scroll.x, 130); near(view.scroll.y, 185)
    view:on_mouse_moved(bx+150, by+145, 70, 80)
    near(view.scroll.x, 60); near(view.scroll.y, 105)
    view:on_mouse_moved(bx+1, by+1, 10000, 10000)
    near(view.scroll.x, 0); near(view.scroll.y, 0)
    view:on_mouse_released(input[1], bx+1, by+1)
  end
  view._pan_space, view.exact_hand = nil, nil
end)

test("zoom preserves page point at the viewport center", function()
  finish_zoom(2)
  view.scroll.x, view.scroll.y, view.scroll.to.x, view.scroll.to.y = 240, 320, 240, 320
  local bx, by, bw, bh = view:get_content_bounds()
  local function center()
    local x,y,w,h = view:exact_page_rect(view.exact_pages[1])
    return (bx + bw/2 - x)/w, (by + bh/2 - y)/h
  end
  local x,y = center()
  view:zoom_in()
  local xx,yy = center()
  assert(math.abs(x-xx)<0.003 and math.abs(y-yy)<0.003)
end)
test("exact text uses page geometry, copies UTF-8 and navigates across pages", function()
  local Text = require "plugins.doclens.exact_text_view"
  local t = Text.new(view, function(s) return s end)
  view.exact_text = t
  finish_zoom(2)
  view.scroll.x, view.scroll.y, view.scroll.to.x, view.scroll.to.y = 0, 0, 0, 0
  local units = {
    {text="汽车", x0=.10, y0=.10, x1=.20, y1=.12},
    {text="租赁", x0=.20, y0=.10, x1=.30, y1=.12},
    {text=string.char(10)},
    {text="系统", x0=.10, y0=.14, x1=.20, y1=.16},
  }
  t:store_page(1, {units=units}); t:store_page(2, {units=units})
  local p = view.exact_pages[1]
  local x,y,w,h = view:exact_page_rect(p)
  local sx, sy = x+w*.102, y+h*.11
  assert(view:on_mouse_pressed("left", sx, sy, 1))
  view:on_mouse_moved(x+w*.199, y+h*.15, 1, 1)
  view:on_mouse_released("left", x+w*.199, y+h*.15)
  assert(view:has_selection())
  local original = system.set_clipboard
  local copied
  system.set_clipboard = function(text) copied = text end
  local ok, result = pcall(view.copy_selection, view)
  system.set_clipboard = original
  assert(ok and result == "汽车租赁" .. string.char(10) .. "系统" and copied == result)
  t:open_search()
  assert(t:input("租赁"))
  t:index_page(1); t:index_page(2)
  assert(#t.find.results == 2)
  t:step(1)
  assert(t.find.current.page == 2)
  local _,_,_,bh = view:get_content_bounds()
  near(view.scroll.to.y, view.exact_pages[2].y_offset + .11 * view.exact_pages[2].target_h - bh/2)
  t:step(-1)
  assert(t.find.current.page == 1)
  t:close_search(); t:close()
  view.exact_text = nil
end)
test("TOC anchors align unique non-heading paragraphs in both directions", function()
  local text = "Unique rescued chapter"
  local duplicate = "Ambiguous chapter title"
  local v = View(USERDIR .. PATHSEP .. "unstyled.docx", {defer_load = true, mode = "reading"})
  v.size.x, v.size.y, v.exact_content_h, v.exact_ready = 680, 610, 3000, true
  v.exact_pages = {{index=1, y_offset=500, target_h=1000}}
  v.exact_pages_map = v.exact_pages
  v.exact_anchors = {{text=text, page=1, y_ratio=.25}, {text=duplicate, page=1, y_ratio=.75}}
  v.md_view = {
    is_ready=function() return true end, get_scrollable_size=function() return 1900 end,
    position={}, size={}, scroll={x=0,y=350,to={x=0,y=350}},
    blocks={{type="paragraph",text=text .. " 7"}, {type="paragraph",text=text},
      {type="paragraph",text=duplicate}, {type="paragraph",text=duplicate}},
    layout={commands={{type="text",y=20,fragments={{text=text .. " 7"}}},
      {type="text",y=350,fragments={{text=text}}}, {type="text",y=700,fragments={{text=duplicate}}},
      {type="text",y=830,fragments={{text=duplicate}}}}},
  }
  local pairs = v:build_scroll_anchor_pairs()
  assert(#pairs == 3 and pairs[2].reading_y == 350 and pairs[2].exact_y == 750)
  local reading = v:capture_scroll_sync()
  v.mode = "exact"; v:apply_scroll_sync(reading)
  near(v.scroll.y, 750)
  local exact = v:capture_scroll_sync()
  v.mode = "reading"; v:apply_scroll_sync(exact)
  near(v.md_view.scroll.y, 350)
  v:dispose()
end)
view:dispose()
print(("%d/%d exact interaction checks passed"):format(checks-failures, checks))
if failures ~= 0 then core.exit_status = 1; os.exit(1) end
