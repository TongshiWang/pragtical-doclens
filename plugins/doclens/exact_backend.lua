-- mod-version:3
local core = require "core"
local common = require "core.common"
local config = require "core.config"
local json = require "core.json"
local word_worker = require "plugins.doclens.word_worker"
local unix = require "plugins.doclens.unix_tools"

local backend = {}

-- v3 invalidates PDF exports and page images made before TOC repair.
backend.CACHE_SCHEMA_VERSION = 3
backend.DEFAULT_DISK_CACHE_LIMIT_MB = 512

local CACHE_ROOT = USERDIR .. PATHSEP .. "cache" .. PATHSEP .. "doclens"
local HELPER_PS1 = USERDIR .. "/plugins/doclens/helpers/win_render.ps1"
local WIN_PDF_WORKER_PS1 = USERDIR .. "/plugins/doclens/helpers/win_pdf_worker.ps1"
local WORKER_IDLE_TIMEOUT_SEC = 45
-- Linux/Unix metadata made before CropBox/rotation fixes must be rebuilt once.
-- Keep the Windows v3 contract and all source fingerprints intact.
local UNIX_LAYOUT_VERSION = PLATFORM ~= "Windows" and 1 or nil

local job_seq = 0
local function next_id(prefix)
  job_seq = job_seq + 1
  return string.format("%s_%d_%d", prefix or "job", math.floor((system.get_time() or 0) * 1000) % 1000000, job_seq)
end

local function safe_lower(s)
  if type(s) ~= "string" then return "" end
  local ok, res = pcall(string.ulower, s)
  if ok and type(res) == "string" then
    return res
  end
  return s:lower()
end

local function truncate_utf8_bytes(s, max_bytes)
  if type(s) ~= "string" or #s <= max_bytes then
    return s or ""
  end
  local n = max_bytes
  while n > 0 do
    local b = s:byte(n + 1)
    if b and b >= 0x80 and b < 0xC0 then
      n = n - 1
    else
      break
    end
  end
  if n <= 0 then
    return "doc"
  end
  return s:sub(1, n)
end

local function path_hash(str)
  local first, second = 5381, 0
  local key = (PLATFORM == "Windows") and safe_lower(common.normalize_path(str)) or str
  for i = 1, #key do
    local b = key:byte(i)
    first = (first * 33 + b) % 4294967296
    second = (second * 65599 + b) % 4294967296
  end
  return string.format("%08x%08x", first, second)
end

function backend.cache_dir_for(path)
  local norm = common.normalize_path(path)
  local leaf = norm:match("([^/\\]+)$") or norm
  local base = leaf:gsub('[%c<>:"/\\|?* ]', "_")
  if #base > 32 then base = truncate_utf8_bytes(base, 32) end
  return CACHE_ROOT .. PATHSEP .. base .. "-" .. path_hash(norm)
end

local function hash_bytes_64(data, h1, h2)
  h1 = h1 or 5381
  h2 = h2 or 2166136261
  for i = 1, #data do
    local b = data:byte(i)
    h1 = (h1 * 33 + b) % 4294967296
    h2 = (h2 * 16777619 + b) % 4294967296
  end
  return h1, h2
end

---Fast stat-only signature (`mtime:size`) requiring zero file content reads.
---@param path string
---@return string? stat_sig
function backend.quick_stat_sig(path)
  local info = path and system.get_file_info(path)
  if not info or info.type ~= "file" then return nil end
  return string.format("%s:%d", tostring(info.modified or 0), tonumber(info.size) or 0)
end

---Compute a versioned fingerprint combining mtime, size, and a full-file streamed content hash.
---@param path string
---@return string? fingerprint
function backend.file_fingerprint(path)
  local info = path and system.get_file_info(path)
  if not info or info.type ~= "file" then return nil end
  local size = tonumber(info.size) or 0
  local mtime = tostring(info.modified or 0)
  local fh = io.open(path, "rb")
  if not fh then
    return string.format("v%d:%s:%d:unreadable", backend.CACHE_SCHEMA_VERSION, mtime, size)
  end
  local h1, h2 = 5381, 2166136261
  while true do
    local chunk = fh:read(65536)
    if not chunk or #chunk == 0 then break end
    h1, h2 = hash_bytes_64(chunk, h1, h2)
  end
  fh:close()
  return string.format("v%d:%s:%d:%08x%08x", backend.CACHE_SCHEMA_VERSION, mtime, size, h1, h2)
end

local function read_json(path)
  local fh = io.open(path, "rb")
  if not fh then return nil end
  local raw = fh:read("*a")
  fh:close()
  if not raw or raw == "" then return nil end
  local ok, data = pcall(json.decode, raw)
  if ok and type(data) == "table" then return data end
  return nil
end

local function atomic_write_file(path, content)
  local dir = common.dirname(path)
  if dir then common.mkdirp(dir) end
  local tmp = string.format("%s.tmp.%s", path, next_id("w"))
  local fh, err = io.open(tmp, "wb")
  if not fh then return false, err end
  local ok_w, werr = fh:write(content)
  fh:flush()
  fh:close()
  if not ok_w then
    pcall(os.remove, tmp)
    return false, werr
  end
  pcall(os.remove, path)
  local ok_mv, merr = os.rename(tmp, path)
  if not ok_mv then
    pcall(os.remove, tmp)
    return false, merr
  end
  return true
end

local function write_json_atomic(path, tbl)
  return atomic_write_file(path, json.encode(tbl))
end

local function rm_rf(dir)
  local info = system.get_file_info(dir)
  if not info then return end
  if info.type ~= "dir" then
    pcall(os.remove, dir)
    return
  end
  for _, name in ipairs(system.list_dir(dir) or {}) do
    rm_rf(dir .. PATHSEP .. name)
  end
  pcall(system.rmdir, dir)
end

local protected_cache_dirs = {}
local last_touch_times = {}
local last_prune_time = 0
local prune_scheduled = false

local function cache_dir_key(dir)
  local norm = common.normalize_path(dir or "")
  return (PLATFORM == "Windows") and safe_lower(norm) or norm
end

local function dir_size_bytes(path)
  local info = path and system.get_file_info(path)
  if not info then return 0 end
  if info.type ~= "dir" then
    return tonumber(info.size) or 0
  end
  local total = 0
  for _, name in ipairs(system.list_dir(path) or {}) do
    total = total + dir_size_bytes(path .. PATHSEP .. name)
  end
  return total
end

local function read_last_access(doc_cache)
  local raw = nil
  local fh = io.open(doc_cache .. PATHSEP .. ".last_access", "rb")
  if fh then
    raw = fh:read(64)
    fh:close()
  end
  local ts = raw and tonumber(raw:match("(%d+%.?%d*)"))
  if ts and ts > 0 then return ts end
  local info = system.get_file_info(doc_cache)
  return (info and tonumber(info.modified)) or 0
end

function backend.touch_cache_dir(doc_cache, force)
  if not doc_cache or doc_cache == "" then return end
  local k = cache_dir_key(doc_cache)
  local now = os.time()
  if not force and last_touch_times[k] and (now - last_touch_times[k]) < 30 then
    return
  end
  common.mkdirp(doc_cache)
  if atomic_write_file(doc_cache .. PATHSEP .. ".last_access", tostring(now)) then
    last_touch_times[k] = now
  end
end

function backend.retain_cache_dir(doc_path)
  if not doc_path or doc_path == "" then return nil end
  local doc_cache = backend.cache_dir_for(doc_path)
  local k = cache_dir_key(doc_cache)
  protected_cache_dirs[k] = (protected_cache_dirs[k] or 0) + 1
  backend.touch_cache_dir(doc_cache, true)
  return doc_cache
end

function backend.release_cache_dir(doc_path)
  if not doc_path or doc_path == "" then return end
  local doc_cache = backend.cache_dir_for(doc_path)
  local k = cache_dir_key(doc_cache)
  local n = (protected_cache_dirs[k] or 0) - 1
  if n <= 0 then
    protected_cache_dirs[k] = nil
  else
    protected_cache_dirs[k] = n
  end
end

local function is_cache_dir_protected(doc_cache)
  return (protected_cache_dirs[cache_dir_key(doc_cache)] or 0) > 0
end

local function is_stale_temp_name(name)
  return name:match("^doclens_tmp_") ~= nil
    or name:match("^%.tmp_") ~= nil
    or name:match("^tmp_render_") ~= nil
    or name:match("^preview_slice_") ~= nil
    or name:match("^prepare_pdf_.*%.cancel$") ~= nil
    or name:match("_job%.json$") ~= nil
    or name:match("_result%.json$") ~= nil
end

local function clean_stale_temps_in_dir(dir)
  local cleaned = 0
  local info = system.get_file_info(dir)
  if not info or info.type ~= "dir" then return 0 end
  for _, name in ipairs(system.list_dir(dir) or {}) do
    local p = dir .. PATHSEP .. name
    local fi = system.get_file_info(p)
    if fi then
      if fi.type == "dir" then
        if name:match("^pages_") or name:match("^zoom_cache") then
          cleaned = cleaned + clean_stale_temps_in_dir(p)
        elseif name:match("^preview_slice_.*%.pdf%.pages$") then
          rm_rf(p)
          cleaned = cleaned + 1
        end
      elseif is_stale_temp_name(name) then
        if pcall(os.remove, p) then
          cleaned = cleaned + 1
        end
      end
    end
  end
  return cleaned
end

local function scale_tag(scale, include_markup)
  local tag = string.format("%.2f", tonumber(scale) or 1.5):gsub("%.", "_")
  if include_markup then
    tag = tag .. "_rev"
  end
  return tag
end

local function check_pages_exist(pages)
  if type(pages) ~= "table" or #pages == 0 then return false end
  for _, p in ipairs(pages) do
    local info = p.path and system.get_file_info(p.path)
    if not info or info.type ~= "file" or (info.size or 0) <= 0 then
      return false
    end
  end
  return true
end

--------------------------------------------------------------------------------
-- Task Handles & Global FIFO Office COM Serial Queue
--------------------------------------------------------------------------------
local office_queue = {}
local office_active = nil
local background_pdf = nil
local office_current_concurrent = 0
local office_max_concurrent = 0
local office_jobs_completed = 0

local function create_handle(kind)
  local h = {
    id = next_id(kind or "task"),
    cancelled = false,
    proc = nil,
    owned_com_pid = nil,
    on_cancel = nil,
  }
  function h:cancel()
    if self.cancelled then return end
    self.cancelled = true
    if self.on_cancel then
      pcall(self.on_cancel, self)
    end
    if self.cancel_file then
      atomic_write_file(self.cancel_file, "cancel")
    elseif self.proc then
      pcall(self.proc.kill, self.proc)
    end
  end
  return h
end

local function remove_from_office_queue(handle)
  for i, item in ipairs(office_queue) do
    if item.handle == handle then
      table.remove(office_queue, i)
      return true
    end
  end
  return false
end

local function acquire_office_slot(handle, on_progress)
  if handle and handle.cancelled then
    return false, "cancelled"
  end
  local entry = { handle = handle }
  office_queue[#office_queue + 1] = entry
  local prev_pos = nil

  while true do
    if handle and handle.cancelled then
      remove_from_office_queue(handle)
      if not office_active and #office_queue == 0 then word_worker.retire_transient() end
      return false, "cancelled"
    end
    if office_active == nil and office_queue[1] == entry then
      table.remove(office_queue, 1)
      office_active = handle
      office_current_concurrent = office_current_concurrent + 1
      if office_current_concurrent > office_max_concurrent then
        office_max_concurrent = office_current_concurrent
      end
      return true
    end
    local pos = 0
    for i, item in ipairs(office_queue) do
      if item == entry then
        pos = i
        break
      end
    end
    if on_progress and pos ~= prev_pos then
      prev_pos = pos
      pcall(on_progress, {
        event = "stage",
        stage = "queued",
        indeterminate = true,
        queue_pos = pos,
      })
    end
    coroutine.yield(0.03)
  end
end

local function release_office_slot(handle)
  if office_active == handle then
    office_active = nil
    office_current_concurrent = math.max(0, office_current_concurrent - 1)
    office_jobs_completed = office_jobs_completed + 1
  else
    remove_from_office_queue(handle)
  end
  if not office_active and #office_queue == 0 then word_worker.retire_transient() end
end

---Expose Office serial queue telemetry for diagnostics and verification tests.
function backend.get_office_queue_stats()
  return {
    active = office_active ~= nil,
    queued = #office_queue,
    current_concurrent = office_current_concurrent,
    max_observed_concurrent = office_max_concurrent,
    jobs_completed = office_jobs_completed,
  }
end

local function kill_owned_com_pid(pid)
  if PLATFORM ~= "Windows" or type(pid) ~= "number" or pid <= 0 then
    return
  end
  coroutine.yield(0.3)
  pcall(process.start, {
    "taskkill", "/PID", tostring(math.floor(pid)), "/F", "/T"
  }, {
    stdin = process.REDIRECT_DISCARD,
    stdout = process.REDIRECT_DISCARD,
    stderr = process.REDIRECT_DISCARD,
  })
end

local function drain_proc_stderr(proc)
  if not proc then return "" end
  local errs = {}
  if type(proc.read_stderr) == "function" then
    for _ = 1, 32 do
      local ok_e, chunk = pcall(proc.read_stderr, proc, 4096)
      if ok_e and type(chunk) == "string" and #chunk > 0 then
        errs[#errs + 1] = chunk
      else
        break
      end
    end
  elseif proc.stderr and type(proc.stderr.read) == "function" then
    for _ = 1, 32 do
      local ok_e, chunk = pcall(proc.stderr.read, proc.stderr, 4096)
      if ok_e and type(chunk) == "string" and #chunk > 0 then
        errs[#errs + 1] = chunk
      else
        break
      end
    end
  end
  return table.concat(errs)
end

--------------------------------------------------------------------------------
-- One-shot PowerShell Helper Execution with Cancellation & Timeouts
--------------------------------------------------------------------------------
local function run_win_helper(job, opts, handle)
  opts = opts or {}
  if handle and handle.cancelled then
    return nil, "cancelled"
  end
  -- A disposable Word converter and the retained runtime must not coexist.
  if (not job.backend or job.backend == "auto" or job.backend == "word")
      and (job.action == "export_pdf" or job.action == "doc_to_docx") then
    word_worker.shutdown()
  end

  local jid = handle and handle.id or next_id("job")
  local job_dir = (opts.job_dir) or CACHE_ROOT .. PATHSEP .. "_jobs"
  common.mkdirp(job_dir)
  local job_file = job_dir .. PATHSEP .. jid .. "_job.json"
  local result_file = job_dir .. PATHSEP .. jid .. "_result.json"
  job.result_file = result_file

  local ok_w, werr = write_json_atomic(job_file, job)
  if not ok_w then
    return nil, "failed to write job file: " .. tostring(werr)
  end
  pcall(os.remove, result_file)

  local cmd = {
    "powershell.exe",
    "-NoProfile",
    "-NonInteractive",
    "-ExecutionPolicy", "Bypass",
    "-File", HELPER_PS1,
    "-JobFile", job_file,
  }
  local proc, err = process.start(cmd, {
    stdin = process.REDIRECT_PIPE,
    stdout = process.REDIRECT_PIPE,
    stderr = process.REDIRECT_PIPE,
  })
  if not proc then
    pcall(os.remove, job_file)
    return nil, err or "failed to spawn powershell.exe"
  end
  if handle then
    handle.proc = proc
  end
  if proc.stdin then pcall(proc.stdin.close, proc.stdin) end

  local timeout_sec = (opts.timeout_ms or 120000) / 1000
  local deadline = system.get_time() + timeout_sec
  local final_res = nil
  local timed_out = false
  local was_cancelled = false

  if proc.stdout then
    local cancel_deadline
    while true do
      if handle and handle.cancelled then
        was_cancelled = true
        if not job.cancel_file then break end
        if not cancel_deadline then
          -- Let Word close its document and run COM teardown even if the
          -- view cancels before the helper has reported its owned PID.
          if not system.get_file_info(job.cancel_file) then atomic_write_file(job.cancel_file, "cancel") end
          cancel_deadline = system.get_time() + 8
        end
      end
      local remaining = math.min(cancel_deadline or deadline, deadline) - system.get_time()
      if remaining <= 0 then
        timed_out = true
        break
      end
      local slice = math.min(0.25, remaining)
      local ok_r, line = pcall(proc.stdout.read, proc.stdout, "line", { timeout = slice, scan = 0.02 })
      if not ok_r then
        if type(line) == "string" and line:find("timeout expired", 1, true) then
          -- Recheck cancellation and total deadline on next iteration
        else
          if handle then handle.proc = nil end
          pcall(proc.kill, proc)
          pcall(proc.wait, proc, 500)
          pcall(os.remove, job_file)
          pcall(os.remove, result_file)
          return nil, "helper read error: " .. tostring(line)
        end
      elseif not line then
        break
      else
        line = line:gsub("[\r\n]+$", "")
        if line ~= "" then
          local ok_j, msg = pcall(json.decode, line)
          if ok_j and type(msg) == "table" then
            if type(msg.owned_com_pid) == "number" and handle then
              -- 0 explicitly clears an earlier converter's private PID on fallback.
              handle.owned_com_pid = msg.owned_com_pid > 0 and msg.owned_com_pid or nil
            end
            if msg.event == "done" or msg.ok ~= nil then
              final_res = msg
            elseif msg.event == "page" then
              if opts.on_page and not (handle and handle.cancelled) then pcall(opts.on_page, msg) end
              if opts.on_progress and not (handle and handle.cancelled) then pcall(opts.on_progress, msg) end
            elseif msg.event == "stage" then
              if opts.on_progress and not (handle and handle.cancelled) then pcall(opts.on_progress, msg) end
            end
          end
        end
      end
    end
  end

  if was_cancelled or timed_out or (handle and handle.cancelled) then
    pcall(proc.kill, proc)
    pcall(proc.wait, proc, 1000)
    if handle then
      handle.proc = nil
      if handle.owned_com_pid and not (job.cancel_file and final_res) then
        kill_owned_com_pid(handle.owned_com_pid)
      end
    end
    pcall(os.remove, job_file)
    pcall(os.remove, result_file)
    if was_cancelled or (handle and handle.cancelled) then
      return nil, "cancelled"
    end
    return nil, string.format("Exact Layout helper timed out after %.1fs", timeout_sec)
  end

  local rc = proc:wait(15000)
  if handle then handle.proc = nil end
  local res = final_res or read_json(result_file)
  local stderr_txt = (not res) and drain_proc_stderr(proc) or ""
  pcall(os.remove, job_file)
  pcall(os.remove, result_file)

  if not res then
    return nil, string.format("helper failed (exit=%s): %s", tostring(rc), stderr_txt)
  end
  if not res.ok then
    return res, res.error or "conversion failed"
  end
  return res
end

--------------------------------------------------------------------------------
-- V3 Persistent Idle-Timeout WinRT PDF Render Worker (Windows)
--------------------------------------------------------------------------------
local pdf_worker = {
  proc = nil,
  pid = nil,
  ready = false,
  busy = false,
  last_used = 0,
  queue = {},
  requests_served = 0,
  respawns = 0,
  unexpected_exit = false,
  watchdog_started = false,
}
local worker_pump_running = false

local function kill_worker_proc()
  local proc = pdf_worker.proc
  pdf_worker.proc = nil
  pdf_worker.pid = nil
  pdf_worker.ready = false
  if proc then
    pcall(proc.kill, proc)
    pcall(proc.wait, proc, 500)
  end
end

function backend.get_worker_stats()
  local alive = pdf_worker.proc ~= nil and pdf_worker.ready == true and pcall(function() return pdf_worker.proc:running() end) and pdf_worker.proc:running() == true
  return {
    running = alive,
    pid = pdf_worker.pid,
    busy = pdf_worker.busy == true,
    queued = #pdf_worker.queue,
    requests_served = pdf_worker.requests_served or 0,
    respawns = pdf_worker.respawns or 0,
  }
end

local function shutdown_pdf_worker()
  local pending = pdf_worker.queue
  pdf_worker.queue = {}
  for _, item in ipairs(pending) do
    if item.handle then item.handle.cancelled = true end
    if item.callback then pcall(item.callback, nil, "cancelled") end
  end

  local proc = pdf_worker.proc
  pdf_worker.proc = nil
  pdf_worker.pid = nil
  pdf_worker.ready = false
  pdf_worker.busy = false
  if proc then
    if proc.stdin then
      pcall(proc.stdin.write, proc.stdin, '{"id":"shutdown","cmd":"shutdown"}\n')
      pcall(proc.stdin.close, proc.stdin)
    end
    local rc = proc:wait(700)
    if rc == nil then
      pcall(proc.kill, proc)
      pcall(proc.wait, proc, 400)
    end
  end
end

function backend.shutdown_worker()
  local active = office_active
  if active and active.cancel_file then active:cancel() end
  word_worker.shutdown()
  if active and active.cancel_file and active.proc then
    -- Let the disposable exporter observe cancellation and close its
    -- read-only document before the host drops the pipes.
    local ok, status = pcall(active.proc.wait, active.proc, 5000)
    if ok and status ~= nil and active.unix_work_dir then rm_rf(active.unix_work_dir) end
  end
  shutdown_pdf_worker()
end

function backend.get_word_worker_stats() return word_worker.stats() end
function backend.word_runtime_supports(path, pref) return word_worker.supports(path, pref) end
function backend.retire_idle_workers()
  local word_idle = not office_active and #office_queue == 0 and word_worker.retire_idle()
  local pdf_idle = not pdf_worker.busy and #pdf_worker.queue == 0
  if pdf_idle and pdf_worker.proc then shutdown_pdf_worker() end
  return word_idle and pdf_idle
end

function backend.drop_word_retention()
  word_worker.drop_retention()
  if not office_active and #office_queue == 0 then word_worker.retire_transient() end
end

function backend.warm_word_runtime(path, pref)
  if not word_worker.supports(path, pref) then return false end
  if office_active or #office_queue > 0 then return false, "busy" end
  common.mkdirp(CACHE_ROOT)
  return word_worker.warm(CACHE_ROOT .. PATHSEP .. next_id("word_stop"), true)
end

local function start_worker_watchdog()
  if pdf_worker.watchdog_started then return end
  pdf_worker.watchdog_started = true
  core.add_thread(function()
    while pdf_worker.proc ~= nil do
      coroutine.yield(5)
      if pdf_worker.proc == nil then break end
      if not pdf_worker.proc:running() then
        pdf_worker.unexpected_exit = true
        kill_worker_proc()
        break
      end
      if not pdf_worker.busy and #pdf_worker.queue == 0
         and (system.get_time() - (pdf_worker.last_used or 0)) >= WORKER_IDLE_TIMEOUT_SEC
      then
        shutdown_pdf_worker()
        break
      end
    end
    pdf_worker.watchdog_started = false
  end)
end

local function ensure_pdf_worker()
  if PLATFORM ~= "Windows" then
    return false, "worker only available on Windows"
  end
  if pdf_worker.proc and pdf_worker.ready and pdf_worker.proc:running() then
    return true
  end
  if pdf_worker.proc ~= nil then
    pdf_worker.unexpected_exit = true
  end
  kill_worker_proc()

  local proc, err = process.start({
    "powershell.exe",
    "-NoProfile",
    "-NonInteractive",
    "-ExecutionPolicy", "Bypass",
    "-File", WIN_PDF_WORKER_PS1,
  }, {
    stdin = process.REDIRECT_PIPE,
    stdout = process.REDIRECT_PIPE,
    stderr = process.REDIRECT_PIPE,
  })
  if not proc then
    return false, err or "failed to spawn win_pdf_worker.ps1"
  end

  local deadline = system.get_time() + 12
  while system.get_time() < deadline do
    local remaining = deadline - system.get_time()
    local ok_r, line = pcall(proc.stdout.read, proc.stdout, "line", { timeout = math.min(0.25, math.max(0.05, remaining)), scan = 0.02 })
    if not ok_r then
      if not (type(line) == "string" and line:find("timeout expired", 1, true)) then
        pcall(proc.kill, proc)
        pcall(proc.wait, proc, 400)
        local stderr_txt = drain_proc_stderr(proc)
        return false, "worker startup read error: " .. tostring(line) .. " " .. stderr_txt
      end
    elseif not line then
      pcall(proc.kill, proc)
      pcall(proc.wait, proc, 400)
      local stderr_txt = drain_proc_stderr(proc)
      return false, "worker exited during startup: " .. stderr_txt
    else
      line = line:gsub("[\r\n]+$", "")
      if line ~= "" then
        local ok_j, msg = pcall(json.decode, line)
        if ok_j and type(msg) == "table" and msg.event == "ready" then
          if pdf_worker.unexpected_exit then
            pdf_worker.respawns = (pdf_worker.respawns or 0) + 1
            pdf_worker.unexpected_exit = false
          end
          pdf_worker.proc = proc
          pdf_worker.pid = msg.worker_pid
          pdf_worker.ready = true
          pdf_worker.last_used = system.get_time()
          start_worker_watchdog()
          return true
        end
      end
    end
  end

  pcall(proc.kill, proc)
  pcall(proc.wait, proc, 400)
  return false, "win_pdf_worker startup timed out"
end

local function worker_send_and_await(payload, on_page, handle, timeout_ms)
  local proc = pdf_worker.proc
  if not proc or not proc:running() or not proc.stdin or not proc.stdout then
    return nil, "worker_died"
  end

  local ok_w, wbytes = pcall(proc.stdin.write, proc.stdin, json.encode(payload) .. "\n")
  if not ok_w or not wbytes then
    return nil, "worker_died"
  end

  local deadline = system.get_time() + ((timeout_ms or 60000) / 1000)
  local cancel_deadline = nil

  while true do
    local now = system.get_time()
    if handle and handle.cancelled then
      cancel_deadline = cancel_deadline or math.min(deadline, now + 1.2)
      if now >= cancel_deadline then
        return nil, "worker_timeout"
      end
    elseif now >= deadline then
      return nil, "worker_timeout"
    end

    local active_limit = cancel_deadline or deadline
    local slice = math.min(0.15, math.max(0.02, active_limit - now))
    local ok_r, line = pcall(proc.stdout.read, proc.stdout, "line", { timeout = slice, scan = 0.01 })
    if not ok_r then
      if not (type(line) == "string" and line:find("timeout expired", 1, true)) then
        return nil, "worker_died"
      end
    elseif not line then
      return nil, "worker_died"
    else
      line = line:gsub("[\r\n]+$", "")
      if line ~= "" then
        local ok_j, msg = pcall(json.decode, line)
        if ok_j and type(msg) == "table" and msg.id == payload.id then
          if msg.event == "page" then
            if on_page and not (handle and handle.cancelled) then
              pcall(on_page, msg)
            end
          elseif msg.event == "done" then
            if handle and handle.cancelled then
              return nil, "cancelled"
            end
            if not msg.ok then
              return msg, msg.error or "worker command failed"
            end
            return msg, nil
          end
        end
      end
    end
  end
end

local function start_worker_pump()
  if worker_pump_running then return end
  worker_pump_running = true
  core.add_thread(function()
    while #pdf_worker.queue > 0 do
      local req = table.remove(pdf_worker.queue, 1)
      if req.handle and req.handle.cancelled then
        if req.callback then pcall(req.callback, nil, "cancelled") end
      else
        pdf_worker.busy = true
        local attempt = 0
        local final_res, final_err
        while attempt < 2 do
          attempt = attempt + 1
          local ok_w, werr = ensure_pdf_worker()
          if not ok_w then
            final_err = werr or "worker_start_failed"
            break
          end
          local res, err = worker_send_and_await(req.payload, req.on_page, req.handle, req.timeout_ms)
          if err == "cancelled" then
            final_err = "cancelled"
            break
          elseif err == "worker_died" or err == "worker_timeout" then
            pdf_worker.unexpected_exit = true
            kill_worker_proc()
            final_err = err
          else
            final_res, final_err = res, err
            break
          end
        end
        pdf_worker.last_used = system.get_time()
        pdf_worker.busy = false
        if req.handle and req.handle.cancelled then
          if req.callback then pcall(req.callback, nil, "cancelled") end
        elseif final_res and final_res.ok then
          pdf_worker.requests_served = (pdf_worker.requests_served or 0) + 1
          if req.callback then pcall(req.callback, final_res, nil) end
        else
          if req.callback then pcall(req.callback, nil, final_err or "worker request failed") end
        end
      end
    end
    worker_pump_running = false
  end)
end

local function enqueue_worker_request(payload, opts, handle, callback)
  opts = opts or {}
  payload.id = payload.id or next_id("wreq")
  local priority = opts.priority or "high"
  local coalesce_key = opts.coalesce_key

  if coalesce_key and coalesce_key ~= "" then
    for i = #pdf_worker.queue, 1, -1 do
      local q = pdf_worker.queue[i]
      if q.coalesce_key == coalesce_key then
        table.remove(pdf_worker.queue, i)
        if q.handle then q.handle.cancelled = true end
        if q.callback then pcall(q.callback, nil, "cancelled") end
      end
    end
  end

  local item = {
    payload = payload,
    priority = priority,
    coalesce_key = coalesce_key,
    on_page = opts.on_page,
    timeout_ms = opts.timeout_ms,
    handle = handle,
    callback = callback,
  }

  if handle then
    local prev_cancel = handle.on_cancel
    handle.on_cancel = function(h)
      for i = #pdf_worker.queue, 1, -1 do
        if pdf_worker.queue[i].handle == h then
          local dropped = table.remove(pdf_worker.queue, i)
          if dropped.callback then pcall(dropped.callback, nil, "cancelled") end
        end
      end
      if prev_cancel then pcall(prev_cancel, h) end
    end
  end

  if priority == "high" then
    local insert_idx = #pdf_worker.queue + 1
    for i, q in ipairs(pdf_worker.queue) do
      if q.priority ~= "high" then
        insert_idx = i
        break
      end
    end
    table.insert(pdf_worker.queue, insert_idx, item)
  else
    pdf_worker.queue[#pdf_worker.queue + 1] = item
  end

  start_worker_pump()
end

function backend.release_pdf_handle(pdf_path)
  if PLATFORM ~= "Windows" or not pdf_path or pdf_path == "" then return end
  if not (pdf_worker.proc and pdf_worker.ready and pdf_worker.proc:running()) then return end
  local norm = common.normalize_path(pdf_path)
  enqueue_worker_request({
    cmd = "close_pdf",
    pdf_path = norm,
  }, {
    priority = "low",
    coalesce_key = "close:" .. safe_lower(norm),
    timeout_ms = 5000,
  }, nil, function() end)
end

local function remove_preview_slice(path)
  if not path then return end
  local function remove_closed_slice()
    core.add_thread(function()
      -- WinRT release is serialized after any active slice raster. Give
      -- Windows a short grace period to finish closing the file mapping.
      for _ = 1, 25 do
        os.remove(path)
        if not system.get_file_info(path) then break end
        coroutine.yield(0.04)
      end
      rm_rf(path .. ".pages")
      os.remove(path .. ".part.pdf")
    end)
  end
  if system.get_file_info(path) and (pdf_worker.proc or worker_pump_running) then
    enqueue_worker_request({cmd = "close_pdf", pdf_path = path}, {timeout_ms = 5000}, nil, remove_closed_slice)
  else
    remove_closed_slice()
  end
end

local function release_worker_pdfs_in_dir(doc_cache)
  for _, name in ipairs({ "exact.pdf", "exact_rev.pdf" }) do
    local p = doc_cache .. PATHSEP .. name
    local fi = system.get_file_info(p)
    if fi and fi.type == "file" then
      backend.release_pdf_handle(p)
    end
  end
end

function backend.get_disk_cache_stats()
  local root_info = system.get_file_info(CACHE_ROOT)
  local total_bytes = 0
  local entries = {}
  if root_info and root_info.type == "dir" then
    for _, name in ipairs(system.list_dir(CACHE_ROOT) or {}) do
      local dir = CACHE_ROOT .. PATHSEP .. name
      local di = system.get_file_info(dir)
      if di and di.type == "dir" then
        local sz = dir_size_bytes(dir)
        total_bytes = total_bytes + sz
        entries[#entries + 1] = {
          dir = dir,
          name = name,
          bytes = sz,
          last_access = read_last_access(dir),
          protected = is_cache_dir_protected(dir),
        }
      end
    end
  end
  return {
    root = CACHE_ROOT,
    total_bytes = total_bytes,
    dir_count = #entries,
    entries = entries,
  }
end

function backend.prune_disk_cache(max_bytes, opts)
  opts = opts or {}
  local cfg_mb = tonumber((config.plugins.doclens or {}).disk_cache_limit_mb) or backend.DEFAULT_DISK_CACHE_LIMIT_MB
  local limit = tonumber(max_bytes) or (math.max(64, cfg_mb) * 1024 * 1024)
  if not opts.allow_small then
    limit = math.max(16 * 1024 * 1024, limit)
  end

  local root_info = system.get_file_info(CACHE_ROOT)
  if not root_info or root_info.type ~= "dir" then
    return { total_bytes = 0, freed_bytes = 0, pruned_dirs = 0, skipped_protected = 0, tmp_cleaned = 0 }
  end

  local tmp_cleaned = 0
  local freed_bytes = 0
  local pruned_dirs = 0

  -- Phase A: clean stale temp files in unprotected directories
  for _, name in ipairs(system.list_dir(CACHE_ROOT) or {}) do
    local dir = CACHE_ROOT .. PATHSEP .. name
    if not is_cache_dir_protected(dir) then
      tmp_cleaned = tmp_cleaned + clean_stale_temps_in_dir(dir)
    end
  end

  local stats = backend.get_disk_cache_stats()
  local total = stats.total_bytes
  if total <= limit then
    return {
      total_bytes = total,
      freed_bytes = freed_bytes,
      pruned_dirs = 0,
      skipped_protected = 0,
      tmp_cleaned = tmp_cleaned,
    }
  end

  local skipped_protected = 0
  local evictable = {}
  for _, entry in ipairs(stats.entries) do
    if entry.protected then
      skipped_protected = skipped_protected + 1
    else
      evictable[#evictable + 1] = entry
    end
  end

  table.sort(evictable, function(a, b)
    if a.last_access == b.last_access then
      return a.name < b.name
    end
    return a.last_access < b.last_access
  end)

  for _, entry in ipairs(evictable) do
    if total <= limit then break end
    release_worker_pdfs_in_dir(entry.dir)
    rm_rf(entry.dir)
    if not system.get_file_info(entry.dir) then
      total = math.max(0, total - entry.bytes)
      freed_bytes = freed_bytes + entry.bytes
      pruned_dirs = pruned_dirs + 1
      last_touch_times[cache_dir_key(entry.dir)] = nil
    end
  end

  return {
    total_bytes = total,
    freed_bytes = freed_bytes,
    pruned_dirs = pruned_dirs,
    skipped_protected = skipped_protected,
    tmp_cleaned = tmp_cleaned,
  }
end

function backend.schedule_disk_prune(force)
  local now = system.get_time()
  if not force and (prune_scheduled or (now - last_prune_time) < 30) then
    return
  end
  prune_scheduled = true
  core.add_thread(function()
    coroutine.yield(0.25)
    prune_scheduled = false
    last_prune_time = system.get_time()
    pcall(backend.prune_disk_cache)
  end)
end

function backend.clear_cache(opts)
  opts = opts or {}
  local force_all = opts.force_all == true
  local stats = backend.get_disk_cache_stats()
  local has_protected = false
  if not force_all then
    for _, entry in ipairs(stats.entries) do
      if entry.protected then
        has_protected = true
        break
      end
    end
  end

  if force_all or not has_protected then
    if pdf_worker.proc and not pdf_worker.busy and #pdf_worker.queue == 0 then
      backend.shutdown_worker()
    end
    rm_rf(CACHE_ROOT)
    common.mkdirp(CACHE_ROOT)
    last_touch_times = {}
    return { removed_dirs = stats.dir_count, skipped_active = 0, freed_bytes = stats.total_bytes }
  end

  local removed, skipped, freed = 0, 0, 0
  for _, entry in ipairs(stats.entries) do
    if entry.protected then
      skipped = skipped + 1
    else
      release_worker_pdfs_in_dir(entry.dir)
      rm_rf(entry.dir)
      if not system.get_file_info(entry.dir) then
        removed = removed + 1
        freed = freed + entry.bytes
        last_touch_times[cache_dir_key(entry.dir)] = nil
      end
    end
  end
  return { removed_dirs = removed, skipped_active = skipped, freed_bytes = freed }
end

local function yield_wait(sec)
  local in_co = coroutine.running() ~= nil
  if in_co and (not coroutine.isyieldable or coroutine.isyieldable()) then
    coroutine.yield(sec)
  else
    system.sleep(sec)
  end
end

local function wait_proc_cancellable(proc, timeout_ms, handle)
  if not proc then return nil, "no process" end
  if handle then handle.proc = proc end
  local start = system.get_time()
  local timeout_sec = (timeout_ms or 120000) / 1000
  while true do
    if handle and handle.cancelled then
      pcall(proc.kill, proc)
      pcall(proc.wait, proc, 500)
      if handle then handle.proc = nil end
      return nil, "cancelled"
    end
    local rc = proc:wait(0)
    if rc ~= nil then
      if handle then handle.proc = nil end
      return rc
    end
    if system.get_time() - start >= timeout_sec then
      pcall(proc.kill, proc)
      pcall(proc.wait, proc, 500)
      if handle then handle.proc = nil end
      return nil, "timeout"
    end
    yield_wait(0.02)
  end
end

local function run_cmd_capture_stdout(argv, timeout_ms, handle)
  local proc = process.start(argv, {
    stdin = process.REDIRECT_DISCARD,
    stdout = process.REDIRECT_PIPE,
    stderr = process.REDIRECT_DISCARD,
  })
  if not proc then return nil, "" end
  if handle then handle.proc = proc end
  local start = system.get_time()
  local timeout_sec = (timeout_ms or 30000) / 1000
  local chunks = {}

  local function drain_stdout()
    local read_any = false
    for _ = 1, 64 do
      local ok_r, chunk = pcall(proc.read_stdout, proc, 8192)
      if ok_r and type(chunk) == "string" and #chunk > 0 then
        chunks[#chunks + 1] = chunk
        read_any = true
      else
        break
      end
    end
    return read_any
  end

  local rc
  while true do
    if handle and handle.cancelled then
      pcall(proc.kill, proc)
      pcall(proc.wait, proc, 500)
      if handle then handle.proc = nil end
      return nil, ""
    end
    local read_any = drain_stdout()
    local status = proc:wait(0)
    if status ~= nil then
      drain_stdout()
      rc = status
      break
    end
    if system.get_time() - start >= timeout_sec then
      pcall(proc.kill, proc)
      pcall(proc.wait, proc, 500)
      if handle then handle.proc = nil end
      return nil, table.concat(chunks)
    end
    yield_wait(read_any and 0.002 or 0.01)
  end

  if handle then handle.proc = nil end
  return rc, table.concat(chunks)
end

local function find_unix_converter(pref)
  if pref == "libreoffice" or pref == "auto" then return unix.soffice() end
end

local function run_unix_conversion(soffice, path, format, work, timeout_ms, handle)
  if handle.cancelled then return nil, "cancelled" end
  local p, err = process.start({
    soffice, "--headless", "--norestore", "--nofirststartwizard",
    "-env:UserInstallation=" .. unix.file_uri(work .. "/profile"),
    "--convert-to", format, "--outdir", work, path,
  })
  if not p then return nil, err end
  return wait_proc_cancellable(p, timeout_ms, handle)
end

local function wait_unix_uno(proc, handle, timeout_ms)
  -- The helper owns a separate group. Give it time to kill its group before
  -- reaping the helper itself, including when a native UNO call is blocked.
  handle.proc = proc
  local deadline = system.get_time() + timeout_ms / 1000
  local grace
  repeat
    local rc = proc:wait(0)
    if rc ~= nil then handle.proc = nil; return rc end
    local now = system.get_time()
    if not grace and (handle.cancelled or now >= deadline) then
      atomic_write_file(handle.cancel_file, "cancel")
      grace = now + 4
    elseif grace and now >= grace then
      pcall(proc.kill, proc)
      pcall(proc.wait, proc, 500)
      handle.proc = nil
      return nil
    end
    yield_wait(.02)
  until false
end

local function try_unix_uno(soffice, path, output, work, deadline, handle)
  local helper = USERDIR .. "/plugins/doclens/helpers/lo_toc_export.py"
  if not unix.is_file(helper) then return end
  local candidates = {}
  if PLATFORM == "Linux" then
    local dir = unix.program_dir(soffice, function(exe)
      local rc, resolved = run_cmd_capture_stdout({ "readlink", "-f", "--", exe }, 2000, handle)
      return rc == 0 and resolved:gsub("[\r\n]+$", "") or nil
    end)
    if dir then
      for _, name in ipairs({ "python", "python3" }) do
        local python = dir .. "/" .. name
        if unix.is_file(python) then candidates[#candidates+1] = python end
      end
    end
  end
  local python = unix.find_program("python3")
  if python then candidates[#candidates+1] = python end
  for _, executable in ipairs(candidates) do
    local ms = math.min(40000, math.floor((deadline - system.get_time()) * 1000))
    if handle.cancelled or ms <= 0 then return end
    local private = work .. "/uno"
    common.mkdirp(private)
    local pdf, meta = private .. "/export.pdf", private .. "/anchors.json"
    handle.cancel_file = private .. "/cancel"
    local proc = process.start({ executable, "-I", helper, soffice, path, pdf,
      unix.file_uri(private .. "/profile"), meta, handle.cancel_file, tostring(ms / 1000) }, {
      stdin = process.REDIRECT_DISCARD, stdout = process.REDIRECT_DISCARD, stderr = process.REDIRECT_DISCARD,
    })
    local rc = proc and wait_unix_uno(proc, handle, ms)
    handle.cancel_file = nil
    local metadata = not handle.cancelled and rc == 0 and read_json(meta)
    local ok = metadata and type(metadata.anchors) == "table" and os.rename(pdf, output)
    rm_rf(private)
    if ok then return metadata.anchors end
  end
end

local function unix_export_pdf(soffice, path, out_pdf, timeout_ms, handle)
  local work = common.dirname(out_pdf) .. "/lo_" .. next_id("u")
  common.mkdirp(work)
  handle.unix_work_dir = work
  local deadline = system.get_time() + (timeout_ms or 120000) / 1000
  local ext = path:lower():match("%.([^./]+)$")
  local anchors
  if ext == "doc" or ext == "docx" then
    anchors = try_unix_uno(soffice, path, out_pdf, work, deadline, handle)
  end
  local ok, err = anchors ~= nil, nil
  local remaining = math.floor((deadline - system.get_time()) * 1000)
  if not ok and not handle.cancelled and remaining > 0 then
    local rc, reason = run_unix_conversion(soffice, path, "pdf", work, remaining, handle)
    err = reason
    if rc == 0 then
      for _, name in ipairs(system.list_dir(work) or {}) do
        if name:lower():match("%.pdf$") then
          ok, err = os.rename(work .. "/" .. name, out_pdf)
          break
        end
      end
    end
  end
  rm_rf(work)
  handle.unix_work_dir = nil
  if handle.cancelled then return nil, "cancelled" end
  if ok then return { anchors = anchors, export_mode = anchors and "libreoffice_uno" or nil } end
  return nil, err or "LibreOffice PDF conversion failed."
end

local function run_unix_render(path, out_pdf, pages_dir, scale, is_pdf, pref, opts, handle)
  opts = opts or {}
  common.mkdirp(pages_dir)
  local pdf_path = is_pdf and path or out_pdf
  local used_backend = "pdf_native"
  local exported

  if opts.on_progress then
    pcall(opts.on_progress, { event = "stage", stage = is_pdf and "pdf_ready" or "exporting_pdf", percent = is_pdf and 30 or 20 })
  end

  if not is_pdf then
    local soffice = find_unix_converter(pref or "auto")
    if not soffice then
      return nil, "LibreOffice (soffice) is required for Exact Layout mode on this OS."
    end
    local err
    exported, err = unix_export_pdf(soffice, path, out_pdf, opts.timeout_ms, handle)
    if not exported then return nil, err end
    used_backend = "libreoffice"
    if opts.on_progress then
      pcall(opts.on_progress, { event = "stage", stage = "pdf_ready", percent = 55 })
    end
  end

  if handle and handle.cancelled then return nil, "cancelled" end

  local dpi = tostring(math.floor(96 * (tonumber(scale) or 1.5)))
  local p_ppm = process.start({
    "pdftoppm", "-png", "-cropbox", "-r", dpi, pdf_path, pages_dir .. PATHSEP .. "page"
  })
  local rc_ppm = p_ppm and wait_proc_cancellable(p_ppm, 120000, handle)
  if rc_ppm ~= 0 then
    if handle and handle.cancelled then return nil, "cancelled" end
    local p_mu = process.start({
      "mutool", "draw", "-F", "png", "-r", dpi, "-o", pages_dir .. PATHSEP .. "page_%d.png", pdf_path
    })
    local rc_mu = p_mu and wait_proc_cancellable(p_mu, 120000, handle)
    if rc_mu ~= 0 then
      return nil, "Install poppler-utils (pdftoppm) or mupdf-tools (mutool) to render Exact Layout pages."
    end
  end

  local list = system.list_dir(pages_dir) or {}
  local pngs = {}
  for _, name in ipairs(list) do
    local idx = name:match("(%d+)%.png$")
    if idx then
      pngs[#pngs + 1] = { page = tonumber(idx), path = pages_dir .. PATHSEP .. name }
    end
  end
  table.sort(pngs, function(a, b) return a.page < b.page end)
  return {
    ok = true,
    backend = used_backend,
    export_mode = exported and exported.export_mode,
    anchors = exported and exported.anchors,
    pdf_path = pdf_path,
    page_count = #pngs,
    pages = pngs,
  }
end

local function invalidate_rendered_png_dirs(doc_cache, rev_slot)
  for _, name in ipairs(system.list_dir(doc_cache) or {}) do
    local is_rev = name:match("_rev$") or name:match("_rev%.json$")
    local match_slot = (rev_slot and is_rev) or (not rev_slot and not is_rev)
    if match_slot and (name == "zoom_cache" or name == "zoom_cache_rev"
       or name:match("^pages_") or name:match("^meta_.*%.json$"))
    then
      local full = doc_cache .. PATHSEP .. name
      if name:match("%.json$") then
        pcall(os.remove, full)
      else
        rm_rf(full)
      end
    end
  end
end

local function ensure_dir_signature(dir_path, expected_sig)
  common.mkdirp(dir_path)
  if UNIX_LAYOUT_VERSION then
    expected_sig = "unix-layout-" .. UNIX_LAYOUT_VERSION .. ":" .. (expected_sig or "")
  end
  if not expected_sig or expected_sig == "" then return end
  local sig_path = dir_path .. PATHSEP .. ".doclens_sig"
  local fh = io.open(sig_path, "rb")
  local existing = fh and fh:read("*a")
  if fh then fh:close() end
  if existing ~= expected_sig then
    for _, name in ipairs(system.list_dir(dir_path) or {}) do
      if name:lower():match("%.png$") then
        pcall(os.remove, dir_path .. PATHSEP .. name)
      end
    end
    atomic_write_file(sig_path, expected_sig)
  end
end

local function is_valid_pdf_meta(meta, expected_sig, pdf_file, expected_markup)
  if type(meta) ~= "table" or meta.ready ~= true then return false end
  if meta.schema_version ~= backend.CACHE_SCHEMA_VERSION then return false end
  if UNIX_LAYOUT_VERSION and meta.unix_layout_version ~= UNIX_LAYOUT_VERSION then return false end
  if meta.signature ~= expected_sig then return false end
  if (meta.include_markup == true) ~= (expected_markup == true) then return false end
  if type(meta.page_count) ~= "number" or meta.page_count <= 0 then return false end
  if type(meta.page_sizes) ~= "table" or #meta.page_sizes ~= meta.page_count then return false end
  local pinfo = pdf_file and system.get_file_info(pdf_file)
  if not pinfo or pinfo.type ~= "file" or (pinfo.size or 0) <= 0 then return false end
  return true
end

local function parse_mutool_box_attrs(line)
  local l = tonumber(line:match('l="([^"]+)"'))
  local b = tonumber(line:match('b="([^"]+)"'))
  local r = tonumber(line:match('r="([^"]+)"'))
  local t = tonumber(line:match('t="([^"]+)"'))
  if l and b and r and t then
    local w = math.floor(math.abs(r - l) * 100 + 0.5) / 100
    local h = math.floor(math.abs(t - b) * 100 + 0.5) / 100
    if w > 0 and h > 0 then
      return { w = w, h = h }
    end
  end
  return nil
end

local function unix_inspect_pdf_sizes(pdf_path, handle)
  local page_sizes = {}
  local rc, out = run_cmd_capture_stdout({ "pdfinfo", "-f", "1", "-l", "10000", pdf_path }, 30000, handle)
  if rc == 0 and out and out ~= "" then
    local cur_page = 0
    for line in out:gmatch("[^\r\n]+") do
      local pnum, w, h = line:match("^Page%s+(%d+)%s+size:%s*([%d.]+)%s+x%s+([%d.]+)")
      if pnum and w and h then
        page_sizes[tonumber(pnum)] = { page = tonumber(pnum), w = tonumber(w), h = tonumber(h) }
      else
        local pnum_r, rot = line:match("^Page%s+(%d+)%s+rot:%s*(-?%d+)")
        if pnum_r and rot then
          local ps = page_sizes[tonumber(pnum_r)]
          if ps and (math.abs(tonumber(rot) or 0) % 180) == 90 then
            ps.w, ps.h = ps.h, ps.w
          end
        else
          local np = line:match("^Pages:%s*(%d+)")
          if np then cur_page = tonumber(np) or 0 end
          local sw, sh = line:match("^Page%s+size:%s*([%d.]+)%s+x%s+([%d.]+)")
          if sw and sh and #page_sizes == 0 and cur_page == 1 then
            page_sizes[1] = { page = 1, w = tonumber(sw), h = tonumber(sh) }
          end
        end
      end
    end
  end

  if #page_sizes == 0 and not (handle and handle.cancelled) then
    local mrc, mout = run_cmd_capture_stdout({ "mutool", "pages", pdf_path }, 30000, handle)
    if mrc == 0 and mout and mout ~= "" then
      local cur_pnum, crop_box, media_box, rotation
      local function finish_page()
        local box = crop_box or media_box
        if cur_pnum and box then
          local w, h = box.w, box.h
          if rotation % 180 == 90 then w, h = h, w end
          page_sizes[cur_pnum] = { page = cur_pnum, w = w, h = h }
        end
        cur_pnum = nil
      end
      for line in mout:gmatch("[^\r\n]+") do
        local pn = line:match('<page%s+pagenum="(%d+)"')
        if pn then
          finish_page()
          cur_pnum = tonumber(pn)
          crop_box, media_box, rotation = nil, nil, 0
        elseif cur_pnum and line:find("<CropBox", 1, true) then
          crop_box = parse_mutool_box_attrs(line) or crop_box
        elseif cur_pnum and line:find("<MediaBox", 1, true) then
          media_box = parse_mutool_box_attrs(line) or media_box
        elseif cur_pnum and line:find("<Rotate", 1, true) then
          rotation = tonumber(line:match('%sv="(-?%d+)"')) or 0
        elseif cur_pnum and line:find("</page>", 1, true) then
          finish_page()
        end
      end
      finish_page()
    end
  end

  if #page_sizes > 0 then
    return {
      ok = true,
      backend = "pdf_native",
      pdf_path = pdf_path,
      page_count = #page_sizes,
      page_sizes = page_sizes,
    }
  end
  return nil
end

---Stage 1 of V2 Exact Layout: resolve or export PDF, then inspect page count and
---exact page dimensions (lightweight, zero bitmap rasterization) so the view can
---build non-jumping placeholders for arbitrarily long documents.
---@param path string
local function pdf_output_paths(path, include_markup, is_pdf)
  local dir = backend.cache_dir_for(path)
  return dir,
    dir .. PATHSEP .. (include_markup and "pdf_meta_rev.json" or "pdf_meta.json"),
    is_pdf and path or (dir .. PATHSEP .. (include_markup and "exact_rev.pdf" or "exact.pdf"))
end

local function home_cache_paths(dir, pref, markup)
  local stem = dir .. PATHSEP .. "preview_home_" .. pref .. (markup and "_rev" or "")
  return stem .. ".pdf", stem .. "_meta.json"
end

local function read_home_cache(pdf, meta_file, sig, pref, markup)
  local meta = read_json(meta_file)
  local stat = backend.quick_stat_sig(pdf)
  if not (stat and meta and meta.schema_version == backend.CACHE_SCHEMA_VERSION
      and meta.signature == sig and meta.pdf_stat == stat and meta.requested_backend == pref
      and meta.include_markup == markup and meta.backend == "word" and type(meta.page_size) == "table"
      and (tonumber(meta.page_size.w) or 0) > 0 and (tonumber(meta.page_size.h) or 0) > 0) then return nil end
  return meta.page_size
end

local function save_home_cache(slice, pdf, meta_file, page_size, sig, pref, markup)
  local f = io.open(slice, "rb")
  if not f then return end
  -- Never block the GUI on copying a very large image-heavy cover.
  local bytes = f:read(4 * 1024 * 1024 + 1)
  f:close()
  if not bytes or #bytes > 4 * 1024 * 1024 or bytes:sub(1, 5) ~= "%PDF-" then return end
  if atomic_write_file(pdf, bytes) then
    write_json_atomic(meta_file, {schema_version=backend.CACHE_SCHEMA_VERSION, signature=sig,
      requested_backend=pref, backend="word", include_markup=markup, page_size=page_size,
      pdf_stat=backend.quick_stat_sig(pdf)})
  end
end

local function clear_home_cache(dir, markup)
  for _, key in ipairs({"word", "auto"}) do
    local pdf, meta = home_cache_paths(dir, key, markup)
    if system.get_file_info(meta) or system.get_file_info(pdf) then
      os.remove(meta)
      remove_preview_slice(pdf)
    end
  end
end

local function preload_path_key(path)
  local norm = common.normalize_path(path)
  return PLATFORM == "Windows" and safe_lower(norm) or norm
end

local function same_warm_export(job, path, sig, markup)
  return job and not job.joined and job.signature == sig and job.markup == markup
    and job.path == preload_path_key(path)
end

-- Never enqueue idle work behind an existing converter. The lease belongs
-- to Reading; after promotion only the foreground handle can cancel it.
function backend.preload_pdf(path, opts, callback)
  if background_pdf or office_active or #office_queue > 0 then return nil, "busy" end
  local sig = opts.signature or backend.file_fingerprint(path)
  if not sig or path:lower():match("%.pdf$") then return end
  local markup = opts.include_markup == true
  local _, meta_file, pdf = pdf_output_paths(path, markup, false)
  if is_valid_pdf_meta(read_json(meta_file), sig, pdf, markup) then return end
  local job = {path = preload_path_key(path), signature = sig, markup = markup,
    options = {backend = opts.backend, include_markup = markup, word_runtime = opts.word_runtime}, done = callback}
  job.options.preload = job
  background_pdf = job
  job.handle = backend.prepare_pdf(path, job.options, function(meta, err)
    job.finished = true
    if background_pdf == job then background_pdf = nil end
    if job.finish then job.finish(meta, err) end
    callback(not job.joined and meta or nil)
  end)
  return {cancel = function()
    if not job.joined and not job.finished then job.handle:cancel() end
  end}
end

---@param opts? table # backend, force, include_markup, focus, on_progress, on_preview, timeout_ms
---@param callback fun(meta?: table, err?: string)
---@return table handle
function backend.prepare_pdf(path, opts, callback)
  opts = opts or {}
  local handle = create_handle("prepare_pdf")
  local sig = backend.file_fingerprint(path)
  if not sig then
    callback(nil, "File does not exist: " .. tostring(path))
    return handle
  end

  local pref = opts.backend or "auto"
  local ext = (path:match("%.([^.]+)$") or ""):lower()
  local is_pdf = (ext == "pdf")
  local include_markup = (opts.include_markup == true) and not is_pdf

  local preload = opts.preload
  if preload then
    handle.on_cancel = function()
      if background_pdf == preload then background_pdf = nil end
      preload.done(nil)
    end
  end
  if not opts.force and not preload and not is_pdf and same_warm_export(background_pdf, path, sig, include_markup) then
    local job = background_pdf
    job.joined, job.finish = true, callback
    job.options.on_progress, job.options.on_preview = opts.on_progress, opts.on_preview
    job.options.focus, job.options.preview_scale = opts.focus, opts.preview_scale
    job.options.retain_word_runtime = opts.retain_word_runtime
    if job.focus_file and opts.focus then write_json_atomic(job.focus_file, opts.focus) end
    if job.replay_preview then job.replay_preview() end
    if opts.on_progress then
      pcall(opts.on_progress, {event = "stage", stage = "exporting_pdf", indeterminate = true, joined_preload = true})
    end
    return job.handle
  end

  local doc_cache, pdf_meta_file, out_pdf = pdf_output_paths(path, include_markup, is_pdf)
  local function forward_progress(ev)
    if opts.on_progress then opts.on_progress(ev) end
  end

  if not opts.force then
    local cached = read_json(pdf_meta_file)
    if is_valid_pdf_meta(cached, sig, out_pdf, include_markup) then
      cached.cache_hit = true
      if not is_pdf then clear_home_cache(doc_cache, include_markup) end
      backend.touch_cache_dir(doc_cache)
      if opts.on_progress then
        pcall(opts.on_progress, {
          event = "stage",
          stage = "cache_hit",
          percent = 100,
          page_count = cached.page_count,
          pdf_path = out_pdf,
          backend = cached.backend,
        })
      end
      callback(cached)
      return handle
    end
  end

  core.add_thread(function()
    if handle.cancelled then return end
    if preload and not preload.joined and (office_active or #office_queue > 0) then
      callback(nil, "busy")
      return
    end
    local res, err
    if PLATFORM ~= "Windows" or is_pdf then
      invalidate_rendered_png_dirs(doc_cache, include_markup)
    end

    if PLATFORM == "Windows" then
      if is_pdf then
        if opts.on_progress then
          pcall(opts.on_progress, { event = "stage", stage = "inspecting_pdf", indeterminate = true })
        end
        local done_w, w_res, w_err = false, nil, nil
        enqueue_worker_request({
          cmd = "inspect_pdf",
          pdf_path = path,
        }, {
          priority = "high",
          timeout_ms = opts.timeout_ms,
        }, handle, function(r, e)
          w_res, w_err = r, e
          done_w = true
        end)
        while not done_w do
          if handle.cancelled then return end
          coroutine.yield(0.01)
        end
        if handle.cancelled then return end
        if w_res and w_res.ok then
          res, err = w_res, nil
        else
          -- Automatic fallback to one-shot win_render.ps1 if persistent worker failed
          res, err = run_win_helper({
            action = "inspect_pdf",
            input_path = path,
          }, {
            job_dir = doc_cache,
            timeout_ms = opts.timeout_ms,
            on_progress = opts.on_progress,
          }, handle)
        end
      else
        local acquired, qerr = acquire_office_slot(handle, opts.on_progress)
        if not acquired then
          if not handle.cancelled then callback(nil, qerr or "cancelled") end
          return
        end
        invalidate_rendered_png_dirs(doc_cache, include_markup)
        -- A queued export must release the PDF *after* it owns the Office slot:
        -- the preceding job may have handed the same path to the render worker.
        if pdf_worker.proc and pdf_worker.ready then
          local rel_done = false
          enqueue_worker_request({cmd = "close_pdf", pdf_path = out_pdf}, {
            priority = "high", timeout_ms = 5000,
          }, nil, function() rel_done = true end)
          local rel_deadline = system.get_time() + 3
          while not rel_done and system.get_time() < rel_deadline and not handle.cancelled do
            coroutine.yield(0.01)
          end
        end
        if handle.cancelled then release_office_slot(handle); return end

        local finalized, full_reported = false, false
        local preview_early = (opts.on_preview or preload) and (pref == "auto" or pref == "word")
        local focus = opts.focus or {}
        -- Word and WinRT use a path-based handoff, not a reusable cache entry.
        -- Only the separate home PDF/metadata pair is eligible for persistence.
        local slice = preview_early and (preload or opts.focus) and
          (doc_cache .. PATHSEP .. "preview_slice_" .. handle.id .. ".pdf") or nil
        local cancel_file = doc_cache .. PATHSEP .. handle.id .. ".cancel"
        local home_pdf, home_meta
        if preview_early and opts.persist_home_preview_cache == true then
          home_pdf, home_meta = home_cache_paths(doc_cache, pref, include_markup)
        end
        local home_size = not opts.force and focus.home and home_pdf and opts.on_preview
          and read_home_cache(home_pdf, home_meta, sig, pref, include_markup)
        if home_size then slice = nil end
        local draw_ack = (slice or home_size) and (doc_cache .. PATHSEP .. handle.id .. ".drawn")
        local function acknowledge_draw()
          if draw_ack and not finalized and not handle.cancelled then atomic_write_file(draw_ack, "drawn") end
        end
        if home_size then
          opts.on_preview({backend="word", pdf_path=home_pdf, page_sizes={home_size}, page_count=1,
            slice_from=1, slice_to=1, target_page=1, provisional=true, cached_home=true,
            drawn=acknowledge_draw})
          backend.touch_cache_dir(doc_cache)
        end
        local focus_file = preload and slice and (slice .. ".focus.json")
        if focus_file then
          preload.focus_file = focus_file
          if preload.joined and opts.focus then write_json_atomic(focus_file, opts.focus) end
        end
        -- Never associate old v3 anchors with a newly published PDF.
        pcall(os.remove, pdf_meta_file)
        local function warm_worker()
          if not (pdf_worker.proc and pdf_worker.ready) then
            enqueue_worker_request({cmd = "ping"}, { priority = "low", timeout_ms = 5000 }, handle)
          end
        end
        local function progress(ev)
          if ev.stage == "exporting_pdf" and opts.on_preview and preview_early then warm_worker() end
          if ev.stage == "pdf_slice_published" and ev.slice_pdf == slice and opts.on_preview then
            local from, to = tonumber(ev.slice_from), tonumber(ev.slice_to)
            local count, target = tonumber(ev.total_pages), tonumber(ev.target_page)
            if not from or not to or not count or not target
                or from < 1 or to < from or to > from + 1 or to > count
                or target < from or target > to then return end
            forward_progress(ev)
            local local_page = target - from + 1
            local request_opts = { priority = "high", timeout_ms = opts.timeout_ms }
            local function publish_preview(r, combined)
              if finalized or full_reported or handle.cancelled or not (r and r.ok)
                  or type(r.page_sizes) ~= "table" or #r.page_sizes ~= to - from + 1 then return end
              if ev.home == true and from == 1 and to == 1 and ev.backend == "word" and home_pdf then
                save_home_cache(slice, home_pdf, home_meta, r.page_sizes[1], sig, pref, include_markup)
                backend.touch_cache_dir(doc_cache)
                backend.schedule_disk_prune()
              end
              local sizes = {}
              for i = 1, count do sizes[i] = r.page_sizes[i - from + 1] or r.page_sizes[1] end
              opts.on_preview({backend = ev.backend, pdf_path = slice, page_sizes = sizes,
                page_count = count, slice_from = from, slice_to = to, provisional = ev.provisional == true,
                drawn = acknowledge_draw,
                target_page = target, target_y_ratio = tonumber(ev.target_y_ratio) or 0,
                combined_preview = combined == true,
                preview_profile = opts.profile and {
                  worker = r.profile, load_ms = r.load_ms, inspect_ms = r.inspect_ms, render_ms = r.render_ms,
                } or nil})
            end
            local function inspect_only()
              enqueue_worker_request({cmd = "inspect_pdf", pdf_path = slice}, request_opts, handle, function(r)
                publish_preview(r, false)
              end)
            end
            if opts.preview_scale then
              enqueue_worker_request({cmd = "inspect_and_render", pdf_path = slice, pages_dir = slice .. ".pages",
                pages = {local_page}, expected_page_count = to - from + 1, scale = opts.preview_scale},
                request_opts, handle, function(r)
                  if finalized or full_reported or handle.cancelled then return end
                  local page = r and type(r.pages) == "table" and r.pages[1]
                  if r and r.ok and page and tonumber(page.page) == local_page
                      and type(r.page_sizes) == "table" and #r.page_sizes == to - from + 1 then
                    publish_preview(r, true)
                  else
                    inspect_only()
                  end
                end)
            else
              inspect_only()
            end
          elseif ev.stage == "pdf_published" then
            if not opts.on_preview then
              if preload then preload.published = ev end
              return
            end
            -- Only the helper's final result may persist v3 metadata/anchors.
            enqueue_worker_request({cmd = "inspect_pdf", pdf_path = out_pdf}, {
              timeout_ms = opts.timeout_ms,
            }, handle, function(r)
              if finalized or handle.cancelled or not (r and r.ok)
                  or type(r.page_sizes) ~= "table" or #r.page_sizes == 0 then return end
              full_reported = true
              opts.on_preview({backend = ev.backend, pdf_path = out_pdf, export_mode = ev.export_mode,
                page_count = r.page_count, page_sizes = r.page_sizes})
              remove_preview_slice(slice)
              slice = nil
            end)
          else
            forward_progress(ev)
          end
        end
        if preload then
          preload.replay_preview = function()
            if preload.published then progress(preload.published) else warm_worker() end
          end
        end
        handle.cancel_file = cancel_file
        local export_job = {
          action = "export_pdf",
          input_path = path,
          out_pdf = out_pdf,
          backend = pref,
          include_markup = include_markup,
          preview_early = preview_early == true,
          slice_pdf = slice,
          draw_ack = draw_ack,
          wait_for_home_draw = home_size ~= nil and home_size ~= false,
          home = focus.home == true,
          profile = opts.profile == true,
          focus_heading = focus.focus_heading,
          focus_ratio = focus.focus_ratio,
          focus_page = focus.focus_page,
          focus_y_ratio = focus.focus_y_ratio,
          focus_file = focus_file,
          cancel_file = cancel_file,
          runtime_cache_dir = CACHE_ROOT,
        }
        local export_opts = {job_dir = doc_cache, timeout_ms = opts.timeout_ms, on_progress = progress}
        local ok_call, r_res, r_err = pcall(function()
          if opts.word_runtime ~= false and word_worker.supports(path, pref) then
            -- A foreground export may use the cached assembly without retaining
            -- Word. A Reading preload may only reuse an already-warmed worker.
            if not preload or preload.joined then
              local stop_file = CACHE_ROOT .. PATHSEP .. next_id("word_stop")
              local retain = opts.retain_word_runtime and opts.retain_word_runtime() == true
              local _, why = word_worker.warm(stop_file, retain)
              while why == "busy" do
                if handle.cancelled then return nil, "cancelled" end
                coroutine.yield(.02)
                if handle.cancelled then return nil, "cancelled" end
                _, why = word_worker.warm(stop_file, retain and opts.retain_word_runtime() == true)
              end
            end
            local r, e, leased = word_worker.run(export_job, export_opts, handle)
            if (r and r.ok) or handle.cancelled or leased then return r, e end
            if e and opts.profile then forward_progress({stage="word_runtime_fallback", error=e}) end
            handle.owned_com_pid = nil
          end
          return run_win_helper(export_job, export_opts, handle)
        end)
        finalized = true
        handle.cancel_file = nil
        os.remove(cancel_file)
        if draw_ack then os.remove(draw_ack) end
        if focus_file then os.remove(focus_file); preload.focus_file = nil end
        if slice then
          -- The completion callback below must stop issuing slice renders
          -- before the queued close command runs.
          remove_preview_slice(slice)
        end
        release_office_slot(handle)
        if not ok_call then
          err = tostring(r_res)
        else
          res, err = r_res, r_err
        end
      end
    else
      local exported
      if not is_pdf then
        local soffice = find_unix_converter(pref or "auto")
        if not soffice then
          callback(nil, "LibreOffice (soffice) is required for Exact Layout mode on this OS.")
          return
        end
        local acquired, qerr = acquire_office_slot(handle, opts.on_progress)
        if not acquired then
          if not handle.cancelled then callback(nil, qerr or "cancelled") end
          return
        end
        if opts.on_progress then
          pcall(opts.on_progress, { event = "stage", stage = "exporting_pdf", indeterminate = true })
        end
        local ok, data, msg = pcall(unix_export_pdf, soffice, path, out_pdf, opts.timeout_ms, handle)
        release_office_slot(handle)
        if handle.cancelled then return end
        if not ok or not data then
          callback(nil, (not ok and tostring(data)) or msg or "LibreOffice PDF conversion failed.")
          return
        end
        exported = data
      end
      res = unix_inspect_pdf_sizes(out_pdf, handle)
      if not res then
        err = "Failed to inspect PDF page dimensions (install poppler-utils or mupdf-tools)."
      end
      if res and exported then
        res.backend, res.export_mode, res.anchors = "libreoffice", exported.export_mode, exported.anchors
      end
    end

    if handle.cancelled then return end
    if res and res.ok and type(res.page_sizes) == "table" and #res.page_sizes > 0 then
      local meta = {
        ready = true,
        schema_version = backend.CACHE_SCHEMA_VERSION,
        unix_layout_version = UNIX_LAYOUT_VERSION,
        signature = sig,
        backend = res.backend or (is_pdf and "pdf_native" or pref),
        export_mode = res.export_mode,
        include_markup = include_markup,
        pdf_path = out_pdf,
        page_count = res.page_count or #res.page_sizes,
        page_sizes = res.page_sizes,
        word_ms = res.word_ms,
        open_ms = res.open_ms,
        export_ms = res.export_ms,
        toc_repair_ms = res.toc_repair_ms,
        anchors_ms = res.anchors_ms,
        anchors = (type(res.anchors) == "table") and res.anchors or nil,
        load_ms = res.load_ms,
        inspect_ms = res.inspect_ms,
      }
      if write_json_atomic(pdf_meta_file, meta) and not is_pdf then clear_home_cache(doc_cache, include_markup) end
      backend.touch_cache_dir(doc_cache, true)
      backend.schedule_disk_prune()
      callback(meta)
    else
      callback(nil, err or (res and res.error) or "Exact Layout PDF preparation failed")
    end
  end)

  return handle
end

---Stage 2 of V2 Exact Layout: rasterize only the requested page numbers at base
---scale (`target_width == 0`) or crisp HD pixel width (`target_width > 0`), serving
---any already-cached PNGs on disk immediately without launching a backend process.
---@param pdf_path string
---@param doc_path string
---@param opts { pages: integer[], scale?: number, target_width?: number, include_markup?: boolean, signature?: string, force?: boolean, priority?: string, coalesce_key?: string, timeout_ms?: integer, on_page?: fun(ev:table) }
---@param callback fun(result?: table, err?: string)
---@return table handle
function backend.render_pages(pdf_path, doc_path, opts, callback)
  opts = opts or {}
  local handle = create_handle("render_pages")
  local req_pages = opts.pages
  if type(pdf_path) ~= "string" or type(req_pages) ~= "table" or #req_pages == 0 then
    callback(nil, "Invalid arguments for render_pages")
    return handle
  end
  local pinfo = system.get_file_info(pdf_path)
  if not pinfo or pinfo.type ~= "file" then
    callback(nil, "PDF not found: " .. tostring(pdf_path))
    return handle
  end

  local ext = ((doc_path or pdf_path):match("%.([^.]+)$") or ""):lower()
  local use_rev_slot = (opts.include_markup == true) and (ext ~= "pdf")
  local scale = tonumber(opts.scale) or 1.5
  local tw = tonumber(opts.target_width) or 0
  local is_zoom = tw > 0
  local q_w = is_zoom and math.min(3200, math.max(400, math.floor((tw + 99) / 100) * 100)) or 0

  local doc_cache = backend.cache_dir_for(doc_path or pdf_path)
  local pages_dir
  if opts.preview_slice then
    pages_dir = pdf_path .. ".pages"
  elseif is_zoom then
    pages_dir = doc_cache .. PATHSEP .. (use_rev_slot and "zoom_cache_rev" or "zoom_cache")
  else
    pages_dir = doc_cache .. PATHSEP .. "pages_" .. scale_tag(scale, use_rev_slot)
  end

  if not opts.preview_slice then ensure_dir_signature(pages_dir, opts.signature) end

  local seen, unique_pages = {}, {}
  for _, pnum in ipairs(req_pages) do
    local n = tonumber(pnum)
    if n and n >= 1 and not seen[n] then
      seen[n] = true
      unique_pages[#unique_pages + 1] = n
    end
  end
  if #unique_pages == 0 then
    callback({ ok = true, cache_hit = true, pages = {} })
    return handle
  end

  local cached_hits = {}
  local missing_pages = {}
  for _, pnum in ipairs(unique_pages) do
    local fname = is_zoom
      and string.format("zoom_p%d_w%d.png", pnum, q_w)
      or string.format("page_%d.png", pnum)
    local ppath = pages_dir .. PATHSEP .. fname
    local fi = not opts.force and system.get_file_info(ppath)
    if fi and fi.type == "file" and (fi.size or 0) > 0 then
      local hit = { page = pnum, path = ppath, width = q_w > 0 and q_w or nil, cache_hit = true }
      cached_hits[#cached_hits + 1] = hit
      if opts.on_page then pcall(opts.on_page, hit) end
    else
      missing_pages[#missing_pages + 1] = pnum
    end
  end

  if #missing_pages == 0 then
    backend.touch_cache_dir(doc_cache)
    callback({ ok = true, cache_hit = true, pages = cached_hits })
    return handle
  end

  core.add_thread(function()
    if handle.cancelled then return end
    if PLATFORM == "Windows" then
      local done_w, w_res, w_err = false, nil, nil
      enqueue_worker_request({
        cmd = "render_pages",
        pdf_path = pdf_path,
        pages_dir = pages_dir,
        pages = missing_pages,
        scale = scale,
        target_width = q_w,
      }, {
        priority = opts.priority or "high",
        coalesce_key = opts.coalesce_key,
        timeout_ms = opts.timeout_ms,
        on_page = opts.on_page,
      }, handle, function(r, e)
        w_res, w_err = r, e
        done_w = true
      end)
      while not done_w do
        if handle.cancelled then return end
        coroutine.yield(0.01)
      end
      if handle.cancelled then return end

      local res, err = w_res, w_err
      if not (opts.preview_slice or opts.quiet) and not (res and res.ok) and err ~= "cancelled" then
        -- Fallback to one-shot helper if persistent worker could not serve request
        res, err = run_win_helper({
          action = "render_pages",
          input_path = pdf_path,
          pages_dir = pages_dir,
          pages = missing_pages,
          scale = scale,
          target_width = q_w,
        }, {
          job_dir = pages_dir,
          timeout_ms = opts.timeout_ms,
          on_page = opts.on_page,
        }, handle)
      end
      if handle.cancelled then return end
      if res and res.ok then
        for _, item in ipairs(res.pages or {}) do
          cached_hits[#cached_hits + 1] = item
        end
        backend.touch_cache_dir(doc_cache)
        backend.schedule_disk_prune()
        callback({
          ok = true,
          pages = cached_hits,
          load_ms = res.load_ms,
          render_ms = res.render_ms,
          worker_pid = res.worker_pid,
        })
      else
        callback(nil, err or "PDF page rendering failed")
      end
    else
      common.mkdirp(pages_dir)
      local dpi = tostring(math.floor(96 * scale))
      for _, pnum in ipairs(missing_pages) do
        if handle.cancelled then return end
        local fname = is_zoom
          and string.format("zoom_p%d_w%d.png", pnum, q_w)
          or string.format("page_%d.png", pnum)
        local out_png = pages_dir .. PATHSEP .. fname
        local stem = string.format("%s%stmp_%s_p%d", pages_dir, PATHSEP, handle.id, pnum)
        local ps = tostring(pnum)
        local ok_render = false
        local ppm_args = is_zoom
          and { "pdftoppm", "-png", "-cropbox", "-singlefile", "-f", ps, "-l", ps,
            "-scale-dimension-before-rotation", "-scale-to-x", tostring(q_w), "-scale-to-y", "-1", pdf_path, stem }
          or  { "pdftoppm", "-png", "-cropbox", "-singlefile", "-f", ps, "-l", ps, "-r", dpi, pdf_path, stem }
        local p_ppm = process.start(ppm_args)
        if p_ppm and wait_proc_cancellable(p_ppm, 60000, handle) == 0 and system.get_file_info(stem .. ".png") then
          pcall(os.remove, out_png)
          os.rename(stem .. ".png", out_png)
          ok_render = true
        else
          pcall(os.remove, stem .. ".png")
          local tmp_mu = out_png .. ".tmp_" .. handle.id
          local mu_args = is_zoom
            and { "mutool", "draw", "-F", "png", "-w", tostring(q_w), "-o", tmp_mu, pdf_path, ps }
            or  { "mutool", "draw", "-F", "png", "-r", dpi, "-o", tmp_mu, pdf_path, ps }
          local p_mu = process.start(mu_args)
          if p_mu and wait_proc_cancellable(p_mu, 60000, handle) == 0 and system.get_file_info(tmp_mu) then
            pcall(os.remove, out_png)
            os.rename(tmp_mu, out_png)
            ok_render = true
          else
            pcall(os.remove, tmp_mu)
          end
        end
        if ok_render then
          local ev = { page = pnum, path = out_png, width = q_w > 0 and q_w or nil }
          cached_hits[#cached_hits + 1] = ev
          if opts.on_page and not handle.cancelled then pcall(opts.on_page, ev) end
        end
      end
      if handle.cancelled then return end
      if #cached_hits > 0 then
        backend.touch_cache_dir(doc_cache)
        backend.schedule_disk_prune()
        callback({ ok = true, pages = cached_hits })
      else
        callback(nil, "Failed to render PDF pages")
      end
    end
  end)

  return handle
end

---Legacy full-document prepare wrapper kept for backward compatibility.
---@param path string
---@param opts? { scale?: number, backend?: string, force?: boolean, include_markup?: boolean, on_progress?: fun(ev:table), on_page?: fun(ev:table) }
---@param callback fun(result?: table, err?: string)
---@return table handle
function backend.prepare_exact(path, opts, callback)
  opts = opts or {}
  local handle = create_handle("prepare_exact")
  local sig = backend.file_fingerprint(path)
  if not sig then
    callback(nil, "File does not exist: " .. tostring(path))
    return handle
  end

  local scale = tonumber(opts.scale) or 1.5
  local pref = opts.backend or "auto"
  local include_markup = opts.include_markup == true
  local ext = (path:match("%.([^.]+)$") or ""):lower()
  local is_pdf = (ext == "pdf")

  local doc_cache = backend.cache_dir_for(path)
  local stag = scale_tag(scale, include_markup and not is_pdf)
  local pages_dir = doc_cache .. PATHSEP .. "pages_" .. stag
  local meta_file = doc_cache .. PATHSEP .. "meta_" .. stag .. ".json"
  local pdf_meta_file = doc_cache .. PATHSEP .. (include_markup and "pdf_meta_rev.json" or "pdf_meta.json")
  local out_pdf = is_pdf and path or (doc_cache .. PATHSEP .. (include_markup and "exact_rev.pdf" or "exact.pdf"))

  if not opts.force then
    local cached = read_json(meta_file)
    if cached and cached.ready == true
       and cached.schema_version == backend.CACHE_SCHEMA_VERSION
       and cached.signature == sig
       and (not UNIX_LAYOUT_VERSION or cached.unix_layout_version == UNIX_LAYOUT_VERSION)
       and check_pages_exist(cached.pages)
    then
      cached.cache_hit = true
      if opts.on_progress then pcall(opts.on_progress, { event = "stage", stage = "cache_hit", percent = 100 }) end
      callback(cached)
      return handle
    end
  end

  core.add_thread(function()
    local res, err
    if PLATFORM == "Windows" then
      local need_export = not is_pdf
      if need_export and not opts.force then
        local pm = read_json(pdf_meta_file)
        local pinfo = system.get_file_info(out_pdf)
        if pm and pm.ready == true
           and pm.schema_version == backend.CACHE_SCHEMA_VERSION
           and pm.signature == sig
           and pinfo and pinfo.type == "file" and (pinfo.size or 0) > 0
        then
          need_export = false
        end
      end

      if need_export then
        local acquired, qerr = acquire_office_slot(handle, opts.on_progress)
        if not acquired then
          if not handle.cancelled then callback(nil, qerr or "cancelled") end
          return
        end
        local ok_call, r_res, r_err = pcall(run_win_helper, {
          action = "export_and_render",
          input_path = path,
          out_pdf = out_pdf,
          pages_dir = pages_dir,
          scale = scale,
          backend = pref,
          include_markup = include_markup,
        }, {
          job_dir = doc_cache,
          timeout_ms = opts.timeout_ms,
          on_progress = opts.on_progress,
          on_page = opts.on_page,
        }, handle)
        release_office_slot(handle)
        if not ok_call then
          err = tostring(r_res)
        else
          res, err = r_res, r_err
        end
      else
        res, err = run_win_helper({
          action = "render_pdf_only",
          input_path = is_pdf and path or out_pdf,
          out_pdf = out_pdf,
          pages_dir = pages_dir,
          scale = scale,
          backend = pref,
        }, {
          job_dir = doc_cache,
          timeout_ms = opts.timeout_ms,
          on_progress = opts.on_progress,
          on_page = opts.on_page,
        }, handle)
      end
    else
      if not is_pdf then
        local acquired, qerr = acquire_office_slot(handle, opts.on_progress)
        if not acquired then
          if not handle.cancelled then callback(nil, qerr or "cancelled") end
          return
        end
        local ok_call, r_res, r_err = pcall(run_unix_render, path, out_pdf, pages_dir, scale, is_pdf, pref, opts, handle)
        release_office_slot(handle)
        if not ok_call then
          err = tostring(r_res)
        else
          res, err = r_res, r_err
        end
      else
        res, err = run_unix_render(path, out_pdf, pages_dir, scale, is_pdf, pref, opts, handle)
      end
    end

    if handle.cancelled then
      return
    end
    if res and res.ok then
      res.ready = true
      res.schema_version = backend.CACHE_SCHEMA_VERSION
      res.unix_layout_version = UNIX_LAYOUT_VERSION
      res.signature = sig
      res.scale = scale
      res.include_markup = include_markup
      write_json_atomic(meta_file, res)
      if not is_pdf and res.pdf_path then
        write_json_atomic(pdf_meta_file, {
          ready = true,
          schema_version = backend.CACHE_SCHEMA_VERSION,
          signature = sig,
          pdf_path = res.pdf_path,
          backend = res.backend,
          export_mode = res.export_mode,
          include_markup = include_markup,
          page_count = res.page_count,
          word_ms = res.word_ms,
          open_ms = res.open_ms,
          export_ms = res.export_ms,
        })
      end
      callback(res)
    else
      callback(nil, err or (res and res.error) or "Exact Layout rendering failed")
    end
  end)

  return handle
end

---Re-render specific pages from the cached high-fidelity PDF at target pixel width for crisp high zoom.
---@param pdf_path string
---@param doc_path string
---@param page_numbers integer[]
---@param target_width number
---@param callback fun(result?: table, err?: string)
---@param opts? { include_markup?: boolean, signature?: string, timeout_ms?: integer, on_page?: fun(ev:table) }
---@return table handle
function backend.rerender_pages(pdf_path, doc_path, page_numbers, target_width, callback, opts)
  opts = opts or {}
  return backend.render_pages(pdf_path, doc_path, {
    pages = page_numbers,
    target_width = target_width or 1600,
    include_markup = opts.include_markup,
    signature = opts.signature,
    priority = "high",
    timeout_ms = opts.timeout_ms,
    on_page = opts.on_page,
  }, callback)
end

local function convert_office_intermediate(path, opts, spec, callback)
  opts = opts or {}
  local handle = create_handle(spec.handle_name)
  local sig = backend.file_fingerprint(path)
  if not sig then
    callback(nil, "File does not exist: " .. tostring(path))
    return handle
  end

  local doc_cache = backend.cache_dir_for(path)
  local out_file = doc_cache .. PATHSEP .. spec.out_filename
  local meta_file = doc_cache .. PATHSEP .. spec.meta_filename

  if not opts.force then
    local cached = read_json(meta_file)
    local info = system.get_file_info(out_file)
    if cached and cached.ready == true
       and cached.schema_version == backend.CACHE_SCHEMA_VERSION
       and cached.signature == sig
       and info and info.type == "file" and (info.size or 0) > 0
    then
      backend.touch_cache_dir(doc_cache)
      callback(out_file)
      return handle
    end
  end

  core.add_thread(function()
    local acquired, qerr = acquire_office_slot(handle, opts.on_progress)
    if not acquired then
      if not handle.cancelled then callback(nil, qerr or "cancelled") end
      return
    end

    if PLATFORM == "Windows" then
      local job = {
        action = spec.win_action,
        input_path = path,
        backend = opts.backend or "auto",
      }
      job[spec.win_out_key] = out_file
      local run_opts = {job_dir = doc_cache, timeout_ms = opts.timeout_ms, on_progress = opts.on_progress}
      local ok_call, res, err = pcall(function()
        if spec.win_action == "doc_to_docx" and word_worker.stats().running and word_worker.supports(path, job.backend) then
          common.mkdirp(doc_cache)
          job.cancel_file = doc_cache .. PATHSEP .. handle.id .. ".cancel"
          handle.cancel_file = job.cancel_file
          local result, message, leased = word_worker.run(job, run_opts, handle)
          if (result and result.ok) or leased or handle.cancelled then return result, message end
          handle.owned_com_pid = nil
        end
        return run_win_helper(job, run_opts, handle)
      end)
      if job.cancel_file then os.remove(job.cancel_file); handle.cancel_file = nil end
      release_office_slot(handle)
      if handle.cancelled then return end
      if ok_call and res and res.ok then
        write_json_atomic(meta_file, {
          ready = true,
          schema_version = backend.CACHE_SCHEMA_VERSION,
          signature = sig,
          output_path = out_file,
          backend = res.backend,
        })
        backend.touch_cache_dir(doc_cache, true)
        backend.schedule_disk_prune()
        callback(out_file)
      else
        callback(nil, (not ok_call and tostring(res)) or err or spec.fail_msg)
      end
    else
      local soffice = find_unix_converter(opts.backend or "auto")
      if not soffice then
        release_office_slot(handle)
        callback(nil, "LibreOffice (soffice) is required to convert " .. spec.unix_fmt .. " files.")
        return
      end
      local tmp_dir = doc_cache .. PATHSEP .. spec.tmp_prefix .. "_" .. next_id("conv")
      common.mkdirp(tmp_dir)
      local rc, reason = run_unix_conversion(soffice, path, spec.unix_fmt, tmp_dir, opts.timeout_ms or 120000, handle)
      release_office_slot(handle)
      if handle.cancelled then
        rm_rf(tmp_dir)
        return
      end
      if rc == 0 then
        local produced
        local pat = "%." .. spec.unix_fmt .. "$"
        for _, name in ipairs(system.list_dir(tmp_dir) or {}) do
          if name:lower():match(pat) then
            produced = tmp_dir .. PATHSEP .. name
            break
          end
        end
        local installed = produced and os.rename(produced, out_file)
        rm_rf(tmp_dir)
        local finfo = installed and system.get_file_info(out_file)
        if finfo and finfo.type == "file" and (finfo.size or 0) > 0 then
          write_json_atomic(meta_file, {
            ready = true,
            schema_version = backend.CACHE_SCHEMA_VERSION,
            signature = sig,
            output_path = out_file,
          })
          backend.touch_cache_dir(doc_cache, true)
          backend.schedule_disk_prune()
          callback(out_file)
          return
        end
      else
        rm_rf(tmp_dir)
      end
      callback(nil, reason or "LibreOffice conversion to ." .. spec.unix_fmt .. " failed.")
    end
  end)

  return handle
end

---Convert legacy/non-OOXML document (.doc, .dot, .rtf, .odt, .wps, .wpt) to a cached .docx for Reading Mode.
---@param path string
---@param opts? { backend?: string, force?: boolean, on_progress?: fun(ev:table) }
---@param callback fun(docx_path?: string, err?: string)
---@return table handle
function backend.convert_doc_to_docx(path, opts, callback)
  return convert_office_intermediate(path, opts, {
    handle_name = "doc_to_docx",
    out_filename = "converted.docx",
    meta_filename = "docx_meta.json",
    win_action = "doc_to_docx",
    win_out_key = "out_docx",
    unix_fmt = "docx",
    tmp_prefix = "lo_doc",
    fail_msg = "Failed to convert document to .docx",
  }, callback)
end

---Convert legacy/ODF presentation (.ppt, .pps, .odp) to a cached .pptx for Reading Mode.
---@param path string
---@param opts? { backend?: string, force?: boolean, on_progress?: fun(ev:table) }
---@param callback fun(pptx_path?: string, err?: string)
---@return table handle
function backend.convert_pres_to_pptx(path, opts, callback)
  return convert_office_intermediate(path, opts, {
    handle_name = "pres_to_pptx",
    out_filename = "converted.pptx",
    meta_filename = "pptx_meta.json",
    win_action = "pres_to_pptx",
    win_out_key = "out_pptx",
    unix_fmt = "pptx",
    tmp_prefix = "lo_pres",
    fail_msg = "Failed to convert presentation to .pptx",
  }, callback)
end

return backend
