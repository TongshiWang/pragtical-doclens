-- One private Word runtime per host, with an additional Windows session mutex
-- and a kill-on-close process job enforced by the helper itself.
local core = require "core"
local json = require "core.json"
local M = {}
local current

local function stop(slot)
  if not slot then return end
  if current == slot then current = nil end
  local f = io.open(slot.stop_file, "wb")
  if f then f:close() end
  local p = slot.proc
  if p.stdin then pcall(p.stdin.close, p.stdin) end
  if p:wait(2000) == nil then
    pcall(p.kill, p)
    pcall(p.wait, p, 1000)
  end
  os.remove(slot.stop_file)
end

function M.shutdown() stop(current) end

function M.supports(path, pref)
  if PLATFORM ~= "Windows" or (pref ~= "auto" and pref ~= "word") then return false end
  local ext = (path:match("%.([^.]+)$") or ""):lower()
  return ext == "docx" or ext == "doc" or ext == "docm" or ext == "dot" or ext == "dotx"
    or ext == "dotm" or ext == "rtf" or ext == "odt" or (pref == "word" and (ext == "wps" or ext == "wpt"))
end

function M.stats()
  local s = current
  local running = s ~= nil and s.proc:running()
  return {running = running, ready = running and s.ready or false,
    owned_pid = running and s.owned_pid or nil, busy = running and s.busy or false}
end

local function read_message(slot, deadline)
  while slot == current and system.get_time() < deadline do
    local ok, line = pcall(slot.proc.stdout.read, slot.proc.stdout, "line", {timeout=.1, scan=.01})
    if ok and not line then return nil, "Word runtime exited" end
    if ok then
      local parsed, msg = pcall(json.decode, (line:gsub("[\r\n]+$", "")))
      if parsed and type(msg) == "table" then return msg end
    elseif not (type(line) == "string" and line:find("timeout expired", 1, true)) then
      return nil, tostring(line)
    end
  end
  return nil, "Word runtime timed out"
end

function M.warm(stop_file)
  if current and current.proc:running() then return true end
  stop(current)
  local p = process.start({"powershell.exe", "-NoProfile", "-NonInteractive", "-STA",
    "-ExecutionPolicy", "Bypass", "-File", USERDIR .. "/plugins/doclens/helpers/win_word_worker.ps1",
    "-StopFile", stop_file}, {stdin=process.REDIRECT_PIPE, stdout=process.REDIRECT_PIPE,
    stderr=process.REDIRECT_DISCARD})
  if not p then return false end
  local s = {proc=p, stop_file=stop_file}
  current = s
  core.add_thread(function()
    local msg = read_message(s, system.get_time() + 15)
    if s ~= current then return end
    if not msg or msg.event ~= "ready" or type(msg.owned_pid) ~= "number" or msg.owned_pid <= 0 then
      stop(s)
      return
    end
    s.owned_pid, s.ready = msg.owned_pid, true
  end)
  return true
end

-- The caller holds the same office slot used by disposable converters. Only
-- reuse a started runtime here; no wakeup or background work for inactive tabs.
function M.run(job, opts, handle)
  local s = current
  if not s or not s.proc:running() then return nil end
  while current == s and not s.ready and not handle.cancelled do coroutine.yield(.01) end
  if handle.cancelled then return nil, "cancelled" end
  if current ~= s or not s.ready then return nil end
  if s.busy then return nil, "Word runtime busy" end
  s.busy = true
  local ok, n = pcall(s.proc.stdin.write, s.proc.stdin, json.encode(job) .. "\n")
  if not ok or not n then stop(s); return nil, "Word runtime write failed" end
  local deadline = system.get_time() + (opts.timeout_ms or 120000) / 1000
  local cancel_deadline
  while current == s and system.get_time() < deadline do
    if handle.cancelled then cancel_deadline = cancel_deadline or (system.get_time() + 6) end
    if cancel_deadline and system.get_time() >= cancel_deadline then break end
    local msg, err = read_message(s, math.min(deadline, system.get_time() + .12))
    if not msg and err ~= "Word runtime timed out" then break end
    if msg and msg.event == "done" then
      s.busy = false
      if handle.cancelled or not msg.ok then stop(s) end
      if handle.cancelled then return nil, "cancelled" end
      return msg, msg.error
    elseif msg and msg.event == "stage" and not handle.cancelled then
      if msg.owned_com_pid == s.owned_pid then handle.owned_com_pid = s.owned_pid end
      if opts.on_progress then pcall(opts.on_progress, msg) end
    end
  end
  if current == s then stop(s) end
  return nil, handle.cancelled and "cancelled" or "Word runtime request failed"
end

return M
