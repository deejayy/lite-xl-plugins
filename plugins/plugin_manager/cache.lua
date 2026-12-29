local core = require "core"
local json = require "libraries.json"

local cache = {}

local ADDON_DIRECTORIES = { "plugins", "libraries", "fonts", "colors" }

-- Changes whenever something gets installed or removed, also outside of the
-- plugin manager, so that cached statuses aren't trusted afterwards.
function cache.fingerprint(roots)
  local parts = {}
  local function add(path)
    local info = system.get_file_info(path)
    if info then
      table.insert(parts, path .. "|" .. tostring(info.modified) .. "|" .. tostring(info.size))
    end
    return info
  end
  for _, root in ipairs(roots) do
    for _, directory in ipairs(ADDON_DIRECTORIES) do
      local path = root .. PATHSEP .. directory
      local names = system.list_dir(path) or {}
      table.sort(names)
      for _, name in ipairs(names) do
        local info = add(path .. PATHSEP .. name)
        if info and info.type == "dir" then add(path .. PATHSEP .. name .. PATHSEP .. "init.lua") end
      end
    end
  end
  return table.concat(parts, "\n")
end

function cache.load(filename)
  local fp = io.open(filename, "rb")
  if not fp then return nil end
  local content = fp:read("*a")
  fp:close()
  local ok, data = pcall(json.decode, content)
  return ok and type(data) == "table" and data or nil
end

function cache.save(filename, data)
  local fp, err = io.open(filename, "wb")
  if not fp then
    core.error("Unable to save the plugin listing cache: %s", err)
    return
  end
  fp:write(json.encode(data))
  fp:close()
end

return cache
