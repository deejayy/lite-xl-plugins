-- Turns the flat addon list of `lpm list` into one row per addon.
--
-- lpm reports an entry for each catalog version (those have a `repository`), and
-- may report further entries for files found on disk which it can't tie to one
-- of them. The latter have no version of their own (lpm defaults it to "1.0"),
-- so the only reliable way to identify them is to compare their contents.

local catalog = {}

local SPECIAL = { plugin_manager = true, json = true }

function catalog.compare_versions(a, b)
  local next_a = tostring(a or ""):gmatch("%d+")
  local next_b = tostring(b or ""):gmatch("%d+")
  while true do
    local x, y = next_a(), next_b()
    if not x and not y then return 0 end
    x, y = tonumber(x) or 0, tonumber(y) or 0
    if x ~= y then return x < y and -1 or 1 end
  end
end

local function read_file(path)
  local fp = io.open(path, "rb")
  if not fp then return nil end
  local content = fp:read("*a")
  fp:close()
  return content and (content:gsub("\r\n", "\n"))
end

-- Returns whether what is installed matches the catalog copy, ignoring line
-- endings, or nil if that can't be determined.
function catalog.same_content(installed_path, catalog_path)
  if not installed_path or not catalog_path then return nil end
  local installed = system.get_file_info(installed_path)
  local source = system.get_file_info(catalog_path)
  if not installed or not source then return nil end

  if source.type == "file" and installed.type == "dir" then
    installed_path = installed_path .. PATHSEP .. "init.lua"
  elseif source.type == "dir" and installed.type == "file" then
    catalog_path = catalog_path .. PATHSEP .. "init.lua"
  elseif source.type == "dir" then
    for _, name in ipairs(system.list_dir(catalog_path) or {}) do
      if name:sub(1, 1) ~= "."
        and not catalog.same_content(installed_path .. PATHSEP .. name, catalog_path .. PATHSEP .. name)
      then
        return false
      end
    end
    return true
  end

  local a, b = read_file(installed_path), read_file(catalog_path)
  if not a or not b then return nil end
  return a == b
end

local function build_row(entries, same_content)
  local versions, on_disk = {}, {}
  for _, entry in ipairs(entries) do
    if entry.repository then
      table.insert(versions, entry)
    else
      on_disk[entry.status] = entry
    end
  end
  table.sort(versions, function(a, b)
    return catalog.compare_versions(a.version, b.version) > 0
  end)

  local latest, installed
  for _, entry in ipairs(versions) do
    if entry.status ~= "incompatible" then latest = latest or entry end
    if entry.status == "installed" then installed = installed or entry end
  end

  -- the newest catalog version with the same contents as a file on disk, and
  -- whether there was anything to compare it against
  local function identify(file)
    local comparable = false
    for _, entry in ipairs(versions) do
      local same = same_content(file.path, entry.path)
      if same then return entry, true end
      if same == false then comparable = true end
    end
    return nil, comparable
  end

  local user_copy = on_disk.orphan or on_disk.upgradable
  local status, entry, installed_version, differs

  local function installed_as(version_entry)
    installed_version = version_entry.version
    local outdated = latest and catalog.compare_versions(installed_version, latest.version) < 0
    return outdated and "upgradable" or "installed"
  end

  if installed then
    status, entry = installed_as(installed), installed
  elseif user_copy then
    entry = user_copy
    local match = identify(user_copy)
    if match then
      status = installed_as(match)
    else
      status = #versions > 0 and "differs" or "orphan"
      installed_version = "?"
    end
  elseif on_disk.bundled then
    status, entry = "bundled", on_disk.bundled
    local match, comparable = identify(entry)
    installed_version = match and match.version or "?"
    if match then
      differs = latest and catalog.compare_versions(match.version, latest.version) < 0
    else
      differs = comparable
    end
  elseif on_disk.core then
    status, entry = "core", on_disk.core
  else
    status = latest and "available" or "incompatible"
    entry = latest or versions[1] or entries[1]
  end

  -- files on disk carry little metadata, so prefer the catalog's
  local info = latest or versions[1] or entry
  if SPECIAL[entry.id] and status ~= "available" and status ~= "incompatible" and status ~= "bundled" then
    status = "special"
  end

  local same_as_latest = status == "bundled" and latest
    and installed_version == latest.version and not differs

  return {
    id = entry.id,
    name = info.name or entry.id,
    type = entry.type,
    status = status,
    differs = differs or false,
    installed_version = installed_version,
    latest_version = latest and latest.version,
    tags = info.tags or {},
    author = info.author,
    description = info.description or entry.description,
    mod_version = info.mod_version,
    bundled = on_disk.bundled ~= nil,
    entry = entry,
    latest = latest,
    can_install = latest ~= nil and (status == "available" or status == "upgradable"
      or status == "differs" or (status == "bundled" and not same_as_latest)),
    can_uninstall = status == "installed" or status == "upgradable"
      or status == "differs" or status == "orphan" or status == "bundled",
  }
end

function catalog.build(addons, same_content)
  local groups, order = {}, {}
  for _, addon in ipairs(addons) do
    local key = tostring(addon.type) .. ":" .. addon.id
    if not groups[key] then
      groups[key] = {}
      table.insert(order, key)
    end
    table.insert(groups[key], addon)
  end

  local rows = {}
  for _, key in ipairs(order) do
    table.insert(rows, build_row(groups[key], same_content or catalog.same_content))
  end
  table.sort(rows, function(a, b)
    if a.id ~= b.id then return a.id < b.id end
    return tostring(a.type) < tostring(b.type)
  end)
  return rows
end

return catalog
