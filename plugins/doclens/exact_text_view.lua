-- Transparent PDF text interaction, independent of rasterization and the Canvas LRU.
local core = require "core"
local style = require "core.style"
local ime = require "core.ime"
local Text = {}
Text.__index = Text
local function clamp(n, lo, hi) return math.max(lo, math.min(hi, n)) end
local function wide(cp)
  -- Poppler provides a whole-word box, not font advances. Approximate common
  -- East Asian wide/fullwidth characters without treating UTF-8 bytes as width.
  return (cp >= 0x1100 and cp <= 0x115f) or (cp >= 0x2e80 and cp <= 0xa4cf and cp ~= 0x303f)
    or (cp >= 0xac00 and cp <= 0xd7a3) or (cp >= 0xf900 and cp <= 0xfaff)
    or (cp >= 0xfe10 and cp <= 0xfe19) or (cp >= 0xfe30 and cp <= 0xfe6f)
    or (cp >= 0xff01 and cp <= 0xff60) or (cp >= 0xffe0 and cp <= 0xffe6)
    or (cp >= 0x20000 and cp <= 0x3fffd)
end
local function utf8_cuts(s)
  local offsets, weights, total, cp = {}, {}, 0
  for i = 1, #s do
    local byte = s:byte(i)
    if byte < 128 or byte > 191 then
      if cp then total = total + (wide(cp) and 2 or 1) end
      offsets[#offsets+1], weights[#weights+1] = i, total
      cp = byte < 128 and byte or byte % (byte < 224 and 32 or byte < 240 and 16 or 8)
    elseif cp then
      cp = cp * 64 + byte % 64
    end
  end
  if cp then total = total + (wide(cp) and 2 or 1) end
  offsets[#offsets+1], weights[#weights+1] = #s+1, total
  return offsets, weights
end
local function lower_bound(list, value)
  local lo, hi = 1, #list
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if list[mid] < value then lo = mid+1 else hi = mid end
  end
  return lo
end
local function at_ratio(run, ratio)
  if run.reverse then ratio = 1-ratio end
  if run.vertical then return (run.x0+run.x1)/2, run.y0 + (run.y1-run.y0)*ratio end
  return run.x0 + (run.x1-run.x0)*ratio, (run.y0+run.y1)/2
end
local function searchable(s)
  local folded = string.ulower and string.ulower(s)
  -- Retain original byte offsets when Unicode folding changes byte length.
  return (folded and #folded == #s and folded or s:lower()):gsub("%s", " ")
end
function Text.new(view, tr, path, opts)
  return setmetatable({view=view, tr=tr, path=path, opts=opts, layers={}, queue={}, tick=0,
    find={query="", caret=1, results={}, by_page={}, scanned={}}}, Text)
end
function Text:store_page(index, page)
  local parts, runs, byte = {}, {}, 1
  for _, u in ipairs((page or {}).units or {}) do
    parts[#parts+1] = u.text
    if u.x0 and u.x1 and u.y0 and u.y1 and u.x1 > u.x0 and u.y1 > u.y0 and #u.text > 0 then
      local dir = u.dir or 0
      local run = {a=byte, b=byte+#u.text, x0=u.x0, x1=u.x1, y0=u.y0, y1=u.y1,
        vertical=dir % 2 == 1, reverse=dir >= 2, hit_lo=u.hit_lo, hit_hi=u.hit_hi}
      if #u.text > 1 then run.offsets, run.weights = utf8_cuts(u.text) end
      runs[#runs+1] = run
    end
    byte = byte + #u.text
  end
  self.tick = self.tick + 1
  self.layers[index] = {text=table.concat(parts), runs=runs, tick=self.tick}
  local oldest, count = index, 0
  for i, layer in pairs(self.layers) do
    count = count + 1
    if layer.tick < self.layers[oldest].tick then oldest = i end
  end
  if count > 12 then self.layers[oldest] = nil end
  return self.layers[index]
end
function Text:layer(index)
  local layer = self.layers[index]
  if layer then self.tick = self.tick + 1; layer.tick = self.tick end
  return layer
end
function Text:open_source()
  if self.tried or not self.path or self.closed then return end
  if self.opts and self.opts.can_start and not self.opts.can_start() then return end
  self.tried = true
  local ok, source = pcall(function()
    return require("plugins.doclens.pdf_text").open(self.path, self.opts)
  end)
  if ok and source then
    if self.closed then source:close()
    else self.source, self.backend = source, source.backend end
  end
end
function Text:fetch(index)
  local layer = self:layer(index)
  if layer then return layer end
  self:open_source()
  if self.source and self.backend then
    local ok, page = pcall(self.source.page, self.source, index)
    if not self.closed then
      self.backend = self.source.backend
      if self.backend then return self:store_page(index, ok and page or nil) end
    end
  end
end

-- A serialized worker prioritizes viewport pages over search and slices the work.
function Text:start_worker()
  if self.worker or not self.path or self.closed then return end
  if self.opts and self.opts.can_start and not self.opts.can_start() then return end
  self.worker = true
  core.add_thread(function()
    while not self.closed do
      self:open_source()
      if not self.source or not self.backend then break end
      local f, index = self.find, next(self.queue)
      local revision = f.revision
      if index then
        self.queue[index] = nil
      elseif self.copy_job then
        self:copy_next()
      elseif f.open and f.needle and f.remaining > 0 then
        local count = #self.view.exact_pages
        repeat
          index = f.next_page
          f.next_page = index % count + 1
        until not f.scanned[index]
      else
        break
      end
      if index then
        local layer = self:fetch(index)
        if not self.closed and f.revision == revision and f.open and f.needle and layer then
          self:index_page(index)
        end
      end
      core.redraw = true
      coroutine.yield()
    end
    self.worker = false
    core.redraw = true
  end)
end
function Text:visible(indices)
  if self.tried and not self.backend and not self.worker then return end
  for _, index in ipairs(indices) do
    if not self:layer(index) then self.queue[index] = true end
  end
  if next(self.queue) then self:start_worker() end
end
function Text:close()
  if self.closed then return end
  self.closed = true
  self:close_search()
  if self.source then self.source:close() end
  self.source, self.copy_job, self.queue, self.layers = nil, nil, {}, {}
end

function Text:hit(x, y, strict)
  local v, best_page, distance = self.view
  local vx, vy, vw, vh = v:get_content_bounds()
  if strict and (x < vx or x >= vx+vw or y < vy or y >= vy+vh) then return end
  for _, p in ipairs(v.exact_pages) do
    local px,py,pw,ph = v:exact_page_rect(p)
    if strict then
      if y >= py and y <= py+ph and x >= px and x <= px+pw then best_page = p; break end
    else
      local d = math.max(py-y, y-py-ph, 0)
      if not distance or d < distance then best_page, distance = p, d end
      if d == 0 then break end
    end
  end
  if not best_page then return end
  local index = best_page.index
  local layer = self:layer(index)
  if not layer then self:visible({index}); return end
  local px,py,pw,ph = v:exact_page_rect(best_page)
  local nx,ny = (x-px)/pw, (y-py)/ph
  local best, best_inline, best_cross
  for _, run in ipairs(layer.runs) do
    local ox = math.max(run.x0-nx, nx-run.x1, 0)
    local oy = math.max(run.y0-ny, ny-run.y1, 0)
    if ox == 0 and oy == 0 then best = run; break end
    local inline, cross = ox, oy
    if run.vertical then inline, cross = oy, ox end
    if run.hit_lo then
      local pos = run.vertical and ny or nx
      inline = math.min(inline, math.max(run.hit_lo-pos, pos-run.hit_hi, 0))
    end
    if (not strict or (inline == 0 and cross == 0))
      and (not best or cross < best_cross or (cross == best_cross and inline < best_inline)) then
      best, best_inline, best_cross = run, inline, cross
    end
  end
  if not best then
    if not strict and self.selecting then return {page=index, byte=ny < .5 and 1 or #layer.text+1} end
    return
  end
  local p, lo, hi = nx, best.x0, best.x1
  if best.vertical then p, lo, hi = ny, best.y0, best.y1 end
  lo, hi = best.hit_lo or lo, best.hit_hi or hi
  local ratio = clamp((p-lo)/(hi-lo), 0, 1)
  if best.reverse then ratio = 1-ratio end
  local pos = ratio < .5 and best.a or best.b
  if best.offsets then
    local weights = best.weights
    local weight = ratio * weights[#weights]
    local i = lower_bound(weights, weight)
    if i > 1 and weight-weights[i-1] < weights[i]-weight then i = i-1 end
    pos = best.a + best.offsets[i] - 1
  end
  return {page=index, byte=pos}
end
function Text:press(x, y)
  local at = self:hit(x, y, true)
  self.first, self.last = at, at
  self.selecting = at ~= nil
  core.redraw = true
  return self.selecting
end
function Text:drag(x, y)
  if not self.selecting then return end
  local v = self.view
  local vx, vy, w, h = v:get_content_bounds()
  local dx, dy = x-clamp(x,vx,vx+w), y-clamp(y,vy,vy+h)
  if dx ~= 0 or dy ~= 0 then
    v.scroll.to.x = v.scroll.x + clamp(dx, -72, 72)
    v.scroll.to.y = v.scroll.y + clamp(dy, -72, 72)
    v:clamp_scroll_position()
    v.scroll.x, v.scroll.y = v.scroll.to.x, v.scroll.to.y
    v:schedule_viewport_render(false)
  end
  local at = self:hit(x, y, false)
  if at then self.last = at end
  core.redraw = true
  return true
end
function Text:release()
  local selecting = self.selecting
  self.selecting = false
  return selecting
end
function Text:selection()
  local a, b = self.first, self.last
  if not a or not b or (a.page == b.page and a.byte == b.byte) then return end
  if a.page > b.page or (a.page == b.page and a.byte > b.byte) then return b,a end
  return a,b
end
local function slice(layer, i, a,b)
  return layer.text:sub(i == a.page and a.byte or 1, i == b.page and b.byte-1 or -1)
end
function Text:copy_next()
  local job = self.copy_job
  local i = job.i
  local layer = self:fetch(i)
  if self.copy_job ~= job or self.closed then return end
  if not layer or self.view.mode ~= "exact" then self.copy_job = nil; return end
  job.parts[#job.parts+1] = slice(layer, i, job.a, job.b)
  if i == job.b.page then
    system.set_clipboard(table.concat(job.parts,"\n"))
    self.copy_job = nil
  else
    job.i = i+1
  end
end
function Text:copy()
  local a,b = self:selection()
  if not a then return false end
  local parts = {}
  for i = a.page, b.page do
    local layer = self:layer(i)
    if not layer then
      if not self.path or (self.tried and not self.backend) then return false end
      self.copy_job = {a=a,b=b,i=i,parts=parts}
      self:start_worker()
      return true
    end
    parts[#parts+1] = slice(layer, i, a,b)
  end
  local text = table.concat(parts,"\n")
  system.set_clipboard(text)
  return text
end

function Text:open_search()
  if not self.find.open then self.find.open = true; self:reset_index() end
  self:start_worker()
  core.redraw = true
end
function Text:close_search()
  if not self.find.open then return false end
  self.find.open, self.find.composition = false, nil
  self.find.results, self.find.by_page, self.find.scanned = {}, {}, {}
  self.find.current, self.find.needle = nil, nil
  if core.active_view == self.view then ime.stop() end
  core.redraw = true
  return true
end
function Text:reset_index()
  local f = self.find
  local count = #self.view.exact_pages
  f.needle = f.query:find("%S") and count > 0 and searchable(f.query) or nil
  f.results, f.scanned, f.by_page, f.current = {}, {}, {}, nil
  f.remaining = f.needle and count or 0
  f.next_page = clamp(self.view.current_page or 1, 1, math.max(1, count))
  f.origin = f.next_page
  f.auto, f.revision = true, (f.revision or 0)+1
  self:start_worker()
  core.redraw = true
end
function Text:edit(action, value)
  local f = self.find
  if not f.open then return false end
  local q,c = f.query,f.caret
  local prev = c-1
  while prev > 1 and q:byte(prev) >= 128 and q:byte(prev) <= 191 do prev = prev-1 end
  local after = c+1
  while after <= #q and q:byte(after) >= 128 and q:byte(after) <= 191 do after = after+1 end
  if action == "left" then f.caret = math.max(1, prev)
  elseif action == "right" then f.caret = math.min(#q+1, after)
  elseif action == "home" then f.caret = 1
  elseif action == "end" then f.caret = #q+1
  elseif action == "backspace" and c > 1 then
    f.query, f.caret = q:sub(1,prev-1)..q:sub(c), prev
  elseif action == "delete" and c <= #q then
    f.query = q:sub(1,c-1)..q:sub(after)
  elseif action == "insert" then
    value = (value or ""):gsub("[%z\r\n]", " ")
    if #q+#value <= 1024 then f.query, f.caret = q:sub(1,c-1)..value..q:sub(c), c+#value end
    f.composition = nil
  end
  if q ~= f.query then self:reset_index() end
  core.redraw = true
  return true
end
function Text:input(value) return self:edit("insert", value) end
function Text:go(match)
  if not match then return end
  self.find.current = match
  local v, p = self.view, self.view.exact_pages_map[match.page]
  if not p then return end
  local _, _, w, h = v:get_content_bounds()
  v.scroll.to.y = p.y_offset + match.y * p.target_h - h/2
  v.scroll.to.x = p.x_offset + match.x * p.target_w - w/2
  v:clamp_scroll_position()
  v:note_scroll_input(v, v.scroll.y, true)
  v.current_page = p.index
  v.scroll.x, v.scroll.y = v.scroll.to.x, v.scroll.to.y
  v:schedule_viewport_render(true)
  core.redraw = true
end
local function cut_ratio(run, byte)
  local o = run.offsets
  if not o then return byte <= run.a and 0 or 1 end
  local i = lower_bound(o, byte-run.a+1)
  return run.weights[i] / run.weights[#o]
end
function Text:index_page(index)
  local f,l = self.find, self:layer(index)
  if not f.needle or f.scanned[index] or not l then return end
  f.scanned[index], f.remaining = true, f.remaining-1
  local hay, pos, j, matches = searchable(l.text), 1, 1, {}
  while pos <= #hay do
    local a,b = hay:find(f.needle,pos,true)
    if not a then break end
    pos = b+1
    while l.runs[j] and l.runs[j].b <= a do j = j+1 end
    local run = l.runs[j]
    if run and run.a <= b then
      -- Poppler may return a single box for most of a CJK line. At high
      -- zoom the center of that box can leave the matched glyphs offscreen.
      local center = (cut_ratio(run, a) + cut_ratio(run, b+1)) / 2
      local x, y = at_ratio(run, center)
      matches[#matches+1] = {page=index, a=a, b=b+1, x=x, y=y}
    end
  end
  f.by_page[index] = matches
  if #matches > 0 then
    -- Pages can arrive out of order. Keep navigation in document order.
    local lo, hi = 1, #f.results
    while lo <= hi do
      local mid = math.floor((lo+hi)/2)
      if f.results[mid].page < index then lo = mid+1 else hi = mid-1 end
    end
    for i = #f.results, lo, -1 do f.results[i+#matches] = f.results[i] end
    for i,m in ipairs(matches) do f.results[lo+i-1] = m end
    if not f.current and f.auto and (index == f.origin or f.scanned[f.origin]) then
      self:go(matches[1])
    end
  end
  if f.remaining == 0 and not f.current and f.auto then self:go(f.results[1]) end
end
function Text:step(delta)
  local f = self.find
  if not f.open or #f.results == 0 then return end
  f.auto = false
  local n = delta > 0 and 0 or 1
  for i,m in ipairs(f.results) do if m == f.current then n = i; break end end
  self:go(f.results[(n+delta-1)%#f.results+1])
end
function Text:draw_page(index, x, y, w, h)
  local l = self:layer(index)
  if not l then return end
  local a,b = self:selection()
  local f = self.find
  local matches = f.open and f.by_page[index]
  local select_page = a and index >= a.page and index <= b.page
  if not select_page and (not matches or #matches == 0) then return end
  local sa = select_page and (index == a.page and a.byte or 1)
  local sb = select_page and (index == b.page and b.byte or #l.text+1)
  local function rect(run, start, stop, color, outline)
    local ax, ay = at_ratio(run, cut_ratio(run, start))
    local bx, by = at_ratio(run, cut_ratio(run, stop))
    local rx, ry, rw, rh
    if run.vertical then
      rx, ry, rw, rh = x+run.x0*w, y+math.min(ay,by)*h, (run.x1-run.x0)*w, math.max(1,math.abs(by-ay)*h)
    else
      rx, ry, rw, rh = x+math.min(ax,bx)*w, y+run.y0*h, math.max(1,math.abs(bx-ax)*w), (run.y1-run.y0)*h
    end
    renderer.draw_rect(rx,ry,rw,rh,color)
    if outline then
      renderer.draw_rect(rx,ry,rw,1,outline)
      renderer.draw_rect(rx,ry+rh-1,rw,1,outline)
    end
  end
  local j, m = 1, matches and matches[1]
  for _,r in ipairs(l.runs) do
    while m and m.b <= r.a do j=j+1; m=matches[j] end
    local k, hit = j, m
    while hit and hit.a < r.b do
      local current = hit == f.current
      rect(r, math.max(hit.a,r.a), math.min(hit.b,r.b), current and {245,150,20,135} or {246,204,42,87},
        current and {174,85,10,225} or nil)
      k=k+1; hit=matches[k]
    end
    if sa and r.a < sb and r.b > sa then rect(r,math.max(sa,r.a),math.min(sb,r.b),{54,129,230,105}) end
  end
end
function Text:draw_search(x,y,w,h)
  local f = self.find
  if not f.open then return end
  local font, p = style.font, style.padding.x
  renderer.draw_rect(x,y,w,h,style.background2)
  renderer.draw_rect(x,y+h-1,w,1,style.divider)
  local count = 0
  if f.current then
    for i,m in ipairs(f.results) do if f.current == m then count = i; break end end
  end
  local status = ("%d / %d%s"):format(count,#f.results,f.needle and f.remaining > 0 and " …" or "")
  if self.view._exact_slice_only then
    status = self.tr("Exporting full document…")
  elseif self.tried and not self.backend then
    status = self.tr("PDF text unavailable — install PDFium or pdftotext")
  end
  local sw = math.min(font:get_width(status)+p,w*0.69)
  local field = math.max(0,w-3*p-sw)
  local text_x, text_y = x+p,y+math.floor((h-font:get_height())/2)
  local prefix = f.query:sub(1,f.caret-1)
  local shown = prefix .. (f.composition or "") .. f.query:sub(f.caret)
  local caret_w = font:get_width(prefix .. (f.composition or ""))
  local offset = math.max(0,caret_w-field+3)
  if field > 0 then
    core.push_clip_rect(text_x,y,field,h)
    renderer.draw_text(font, shown == "" and self.tr("Find in document") or shown,
      text_x-offset,text_y,shown == "" and style.dim or style.text)
    if core.active_view == self.view then
      renderer.draw_rect(text_x+caret_w-offset,text_y,1,font:get_height(),style.caret)
      if core.window then ime.set_location(text_x+caret_w-offset,text_y,1,font:get_height()) end
    end
    core.pop_clip_rect()
  end
  local status_x = x+w-sw-p
  core.push_clip_rect(status_x,y,sw+p,h)
  renderer.draw_text(font,status,status_x,text_y,style.dim)
  core.pop_clip_rect()
end

return Text
