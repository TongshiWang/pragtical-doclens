-- Path helpers for the optional Unix document tools. No probing at require time.
local unix = {}

function unix.file_uri(path)
  -- Preserve slash separators and RFC 3986 unreserved ASCII; encode UTF-8 bytes.
  return "file://" .. (path:gsub("[^A-Za-z0-9/_.~-]", function(c) return ("%%%02X"):format(c:byte()) end))
end

function unix.is_file(path)
  local info = path and system.get_file_info(path)
  return info and info.type == "file"
end

function unix.find_program(name)
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    if dir:sub(1, 1) == "/" then
      local path = dir .. "/" .. name
      if unix.is_file(path) then return path end
    end
  end
end

function unix.soffice()
  return unix.find_program("soffice") or unix.find_program("libreoffice")
end

function unix.program_dir(soffice, resolve)
  local path = resolve(soffice)
  if type(path) ~= "string" or path:sub(1, 1) ~= "/" or not unix.is_file(path) then path = soffice end
  return path:match("^(.*)/[^/]+$")
end

return unix
