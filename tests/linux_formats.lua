assert(PLATFORM == "Linux" and USERDIR == os.getenv("DOCLENS_TEST_USERDIR"))
local backend = require "plugins.doclens.exact_backend"
local core = require "core"
local project = assert(os.getenv("DOCLENS_LINUX_PROJECT"))

local function run()
  local launches = os.getenv("DOCLENS_LINUX_XDG_LOG")
  if launches then
    local View = require "plugins.doclens.view"
    local path = project .. '/中文 & $literal "quote".docx'
    local f = assert(io.open(path, "wb")); f:close()
    assert(View.open_in_system(path))
    local function expect(value)
      local deadline = system.get_time()+4
      repeat
        local out = io.open(launches, "rb")
        if out then
          local recorded = out:read("*a"); out:close()
          if recorded:find(value, 1, true) then return end
        end
        system.sleep(.01)
      until system.get_time() >= deadline
      error("xdg-open did not receive one literal argument: " .. value)
    end
    expect("1:" .. path .. "\n")
    assert(View.reveal_in_folder(path))
    expect("1:" .. project .. "\n")
    print("PASS xdg-open argv and containing-folder dispatch (isolated launcher stub)")
    return
  end
  if os.getenv("DOCLENS_LINUX_NO_UNZIP") == "1" then
    local parser = require "plugins.doclens.docx_parser"
    local ok, err = parser.unzip(project .. "/中文 样本.docx", USERDIR .. "/unpacked")
    assert(not ok and err:find("Install unzip or bsdtar", 1, true), err)
    print("PASS GNU tar is not a ZIP fallback; missing-tool diagnostic")
    return
  end
  for _, ext in ipairs({"doc", "odt", "rtf", "ppt", "odp"}) do
    local presentation = ext == "ppt" or ext == "odp"
    local input = project .. (presentation and "/中文 & 演示." or "/中文 & 文字.") .. ext
    local convert = presentation and backend.convert_pres_to_pptx or backend.convert_doc_to_docx
    local value, err, done
    convert(input, {force=true, timeout_ms=15000}, function(v,e) value,err,done=v,e,true end)
    local deadline = system.get_time()+17
    repeat
      for key, thread in pairs(core.threads) do
        if thread.wake <= system.get_time() then
          local ok, delay = coroutine.resume(thread.cr); assert(ok, delay)
          if coroutine.status(thread.cr) == "dead" then core.threads[key] = nil
          else thread.wake = system.get_time() + (delay or 0) end
        end
      end
      if not done then system.sleep(.005) end
    until done or system.get_time() >= deadline
    local file = assert(io.open(assert(value, err or "conversion timed out"), "rb"))
    assert(file:read(4) == "PK\003\004", "missing OOXML ZIP magic"); file:close()
    local dir = USERDIR .. "/check-" .. ext
    assert(require("plugins.doclens.docx_parser").unzip(value, dir))
    local entry = dir .. (presentation and "/ppt/presentation.xml" or "/word/document.xml")
    assert(system.get_file_info(entry), "converted OOXML is missing its document entry")
    print("PASS legacy " .. ext .. " -> " .. (presentation and "pptx" or "docx"))
  end
end
local ok, err = xpcall(run, debug.traceback)
backend.shutdown_worker()
if not ok then io.stderr:write(err, "\n"); os.exit(1) end
