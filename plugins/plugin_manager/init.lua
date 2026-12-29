-- mod-version:3 --lite-xl 2.1 --priority:5

local core = require "core"
local common = require "core.common"
local config = require "core.config"
local command = require "core.command"
local json = require "libraries.json"
local keymap = require "core.keymap"
local style = require "core.style"
local catalog = require "plugins.plugin_manager.catalog"
local cache = require "plugins.plugin_manager.cache"


local PluginManager = {
  last_refresh = nil,
  requires_restart = false
}
local binary_extension = (PLATFORM == "Windows" and ".exe" or (PLATFORM == "Android" and ".so" or ""))
config.plugins.plugin_manager = common.merge({
  lpm_binary_name = "lpm." .. ARCH .. binary_extension,
  lpm_binary_path = nil,
  show_libraries = false,
  -- Seconds before the repositories are fetched again.
  cache_ttl = 24 * 60 * 60,
  -- Seconds before fetching is tried again automatically after it failed.
  retry_delay = 60 * 60,
  -- Seconds lpm may stay silent before it is considered stuck and killed.
  timeout = 30,
  -- Where the plugin listing is cached.
  cache_file = USERDIR .. PATHSEP .. "plugin_manager_cache.json",
  -- Where the filters of the plugin view are remembered.
  state_file = USERDIR .. PATHSEP .. "plugin_manager_state.json",
  -- Restarts the plugin manager on changes.
  restart_on_change = true,
  -- Path to a folder where lpm stores configuration files
  configdir = nil,
  -- Path to a folder where lpm stores temporary files
  tmpdir = nil,
  -- Path to a local copy of all repositories.
  cachedir = nil,
  -- Path to the folder that holds user-specified plugins.
  userdir = USERDIR,
  -- Path to ssl certificate directory or bunde. Nil will auto-detect.
  ssl_certs = nil,
  -- Whether or not to force install things.
  force = false,
  -- Dumps commands that run to stdout, as well as responses from lpm.
  debug = false,
  -- A list of addons to apply to the system bottle.
  addons = nil
}, config.plugins.plugin_manager)

if not config.plugins.plugin_manager.lpm_binary_path then
  local paths = {
    DATADIR .. PATHSEP .. "plugins" .. PATHSEP .. "plugin_manager" .. PATHSEP .. config.plugins.plugin_manager.lpm_binary_name,
    USERDIR .. PATHSEP .. "plugins" .. PATHSEP .. "plugin_manager" .. PATHSEP .. config.plugins.plugin_manager.lpm_binary_name,
    DATADIR .. PATHSEP .. "plugins" .. PATHSEP .. "plugin_manager" .. PATHSEP .. "lpm" .. binary_extension,
    USERDIR .. PATHSEP .. "plugins" .. PATHSEP .. "plugin_manager" .. PATHSEP .. "lpm" .. binary_extension,
  }
  local path, s = os.getenv("PATH"), 1
  while true do
    local _, e = path:find(":", s)
    table.insert(paths, path:sub(s, e and (e-1) or #path) .. PATHSEP .. config.plugins.plugin_manager.lpm_binary_name)
    table.insert(paths, path:sub(s, e and (e-1) or #path) .. PATHSEP .. "lpm" .. binary_extension)
    if not e then break end
    s = e + 1
  end
  for i, path in ipairs(paths) do
    if system.get_file_info(path) then
      config.plugins.plugin_manager.lpm_binary_path = path
      break
    end
  end
end
if not config.plugins.plugin_manager.lpm_binary_path then error("can't find lpm binary, please supply one with config.plugins.plugin_manager.lpm_binary_path") end

local Promise = { }
function Promise:__index(idx) return rawget(self, idx) or Promise[idx] end
function Promise.new(result) return setmetatable({ result = result, success = nil, _done = { }, _fail = { } }, Promise) end
function Promise:done(done) if self.success == true then done(self.result) else table.insert(self._done, done) end return self end
function Promise:fail(fail) if self.success == false then fail(self.result) else table.insert(self._fail, fail) end return self end
function Promise:resolve(result) self.result = result self.success = true for i,v in ipairs(self._done) do core.try(v, result) end return self end
function Promise:reject(result) self.result = result self.success = false for i,v in ipairs(self._fail) do core.try(v, result) end return self end
function Promise:forward(promise) self:done(function(data) promise:resolve(data) end) self:fail(function(data) promise:reject(data) end) return self end

local function join(joiner, t) local s = "" for i,v in ipairs(t) do if i > 1 then s = s .. joiner end s = s .. v end return s end

local running_processes = {}
local polling = false
local default_arguments = {
  "--mod-version=" .. (rawget(_G, "MOD_VERSION") or MOD_VERSION_STRING), -- #workaround hack for new system.
  "--datadir=" .. DATADIR,
  "--binary=" .. EXEFILE,
  "--assume-yes"
}
if config.plugins.plugin_manager.ssl_certs then table.insert(default_arguments, "--ssl-certs") table.insert(default_arguments, config.plugins.plugin_manager.ssl_certs) end
if config.plugins.plugin_manager.force then table.insert(default_arguments, "--force") end

local function consume_progress(process)
  while true do
    local line, rest = process.output:match('^({"progress"[^\n]*)\n(.*)$')
    if not line then return end
    process.output = rest
    if process.progress then
      local ok, data = pcall(json.decode, line)
      if ok then core.try(process.progress, data.progress) end
    end
  end
end

-- lpm reports errors as JSON, but a crash or a broken binary may print anything
local function error_message(output, code)
  local ok, data = pcall(json.decode, output)
  if ok and type(data) == "table" and data.error then return tostring(data.error) end
  output = output:match("^%s*(.-)%s*$")
  return output ~= "" and output or ("lpm exited with code " .. tostring(code))
end

-- Returns whether the process is finished, whether it succeeded, its output or
-- error message, and whether anything was read.
local function poll(process)
  local received, closed = false, false
  for _, stream in ipairs({ "stdout", "stderr" }) do
    while true do
      local chunk = process.proc["read_" .. stream](process.proc, 2048)
      if not chunk or #chunk == 0 then
        if stream == "stdout" then closed = not chunk end
        break
      end
      received = true
      if config.plugins.plugin_manager.debug then io.stdout:write(chunk) io.stdout:flush() end
      if stream == "stdout" then
        process.output = process.output .. chunk
        consume_progress(process)
      else
        process.errors = process.errors .. chunk
      end
    end
  end
  if received then process.last_output = system.get_time() end

  local code = closed and process.proc:returncode()
  if code == 0 then return true, true, process.output, received end
  if code then return true, false, error_message(process.errors, code), received end
  if system.get_time() - process.last_output > config.plugins.plugin_manager.timeout then
    pcall(process.proc.kill, process.proc)
    return true, false, "lpm did not respond for " .. config.plugins.plugin_manager.timeout .. " seconds", received
  end
  return false, nil, nil, received
end

local function fail_command(promise, command_line, message)
  core.error("%s", "error running " .. command_line .. ": " .. message)
  promise:reject(message)
end

local function poll_processes()
  while #running_processes > 0 do
    local has_output = false
    local i = 1
    while i <= #running_processes do
      local process = running_processes[i]
      local ok, finished, success, value, received = pcall(poll, process)
      if not ok then finished, success, value = true, false, tostring(finished) end
      has_output = has_output or received
      if finished then
        table.remove(running_processes, i)
        if success then
          process.promise:resolve(value)
        else
          fail_command(process.promise, process.command_line, value)
        end
      else
        i = i + 1
      end
    end
    coroutine.yield(has_output and 0.001 or 0.05)
  end
  polling = false
end

local function resolve_path(path)
  if type(path) == 'function' then return path() end
  return path
end

local function run(cmd, options)
  options = options or {}
  table.insert(cmd, 1, config.plugins.plugin_manager.lpm_binary_path)
  table.insert(cmd, "--json")
  table.insert(cmd, "--quiet")
  table.insert(cmd, "--progress")
  if options.configdir or config.plugins.plugin_manager.configdir then table.insert(cmd, "--configdir=" .. resolve_path(options.configdir or config.plugins.plugin_manager.configdir)) end
  if options.tmpdir or config.plugins.plugin_manager.tmpdir then table.insert(cmd, "--tmpdir=" .. resolve_path(options.tmpdir or config.plugins.plugin_manager.tmpdir)) end
  if options.cachedir or config.plugins.plugin_manager.cachedir then table.insert(cmd, "--cachedir=" .. resolve_path(options.cachedir or config.plugins.plugin_manager.cachedir)) end
  table.insert(cmd, "--userdir=" .. resolve_path(options.userdir or config.plugins.plugin_manager.userdir or USERDIR))
  for i,v in ipairs(default_arguments) do table.insert(cmd, v) end
  if config.plugins.plugin_manager.debug then for i, v in ipairs(cmd) do io.stdout:write((i > 1 and " " or "") .. v) end io.stdout:write("\n") io.stdout:flush() end
  local promise = Promise.new()
  local command_line = join(" ", cmd)
  local ok, proc, err = pcall(process.start, cmd)
  if not ok or not proc then
    fail_command(promise, command_line, tostring((not ok and proc) or err or "unable to start lpm"))
    return promise
  end
  table.insert(running_processes, {
    proc = proc, promise = promise, command_line = command_line, progress = options.progress,
    output = "", errors = "", last_output = system.get_time()
  })
  if not polling then
    polling = true
    core.add_thread(poll_processes)
  end
  return promise
end


local function cache_key()
  return table.concat({ default_arguments[1], DATADIR, resolve_path(config.plugins.plugin_manager.userdir or USERDIR) }, "|")
end

local function fingerprint()
  return cache.fingerprint({ DATADIR, resolve_path(config.plugins.plugin_manager.userdir or USERDIR) })
end

local function read_cache()
  local data = cache.load(config.plugins.plugin_manager.cache_file)
  if data and data.key == cache_key() then return data end
end

function PluginManager:apply_listing(data)
  self.addons = json.decode(data.addons)["addons"]
  table.sort(self.addons, function(a,b) return a.id < b.id end)
  self.plugins = catalog.build(self.addons)
  self.repositories = data.repositories and json.decode(data.repositories)["repositories"]
  self.last_refresh = data.updated
  self.fetch_failed = data.fetch_failed
  self.fetch_error = data.fetch_error
  self.fingerprint = data.fingerprint
  core.redraw = true
end

-- Keeps the listing, but forces it to be read again from lpm the next time.
function PluginManager:invalidate(updated)
  self.fingerprint = nil
  if updated then self.fetch_failed, self.fetch_error = nil, nil end
  local data = read_cache()
  if data then
    data.fingerprint = nil
    if updated then
      data.updated, data.fetch_failed, data.fetch_error = updated, nil, nil
    end
    cache.save(config.plugins.plugin_manager.cache_file, data)
  end
end

-- Lists the addons through lpm. With `options.force`, the repositories are
-- fetched first; if that fails, what lpm already has locally is listed.
function PluginManager:refresh(options)
  options = options or {}
  if self.refreshing and (self.refreshing.force or not options.force) then
    return self.refreshing.promise
  end
  local prom = Promise.new()
  local current = { promise = prom, force = options.force }
  self.refreshing = current

  local function finish()
    if self.refreshing == current then self.refreshing = nil end
  end
  local data = read_cache()
  local function fail(err)
    finish()
    -- an outdated listing is better than none
    if not self.plugins and data then pcall(self.apply_listing, self, data) end
    prom:reject(err)
  end

  local updated = data and data.updated
  local fetch_failed = data and data.fetch_failed
  local fetch_error = data and data.fetch_error

  -- Unless `online`, lpm is kept from downloading anything while listing.
  local function list(online)
    local flags = not online and "--no-network" or nil
    -- it can't do without a repository which was never downloaded
    local list_failed = online and fail or function() list(true) end

    run({ "list", flags }, options):done(function(addons)
      run({ "repo", "list", flags }, options):done(function(repositories)
        local listing = {
          key = cache_key(),
          updated = updated,
          fetch_failed = fetch_failed,
          fetch_error = fetch_error,
          fingerprint = fingerprint(),
          addons = addons,
          repositories = repositories
        }
        local ok, err = pcall(self.apply_listing, self, listing)
        if not ok then
          core.error("Unable to read the plugin listing: %s", err)
          return fail(err)
        end
        cache.save(config.plugins.plugin_manager.cache_file, listing)
        finish()
        prom:resolve(self.addons)
      end):fail(list_failed)
    end):fail(list_failed)
  end

  if options.force then
    run({ "update" }, options):done(function()
      updated, fetch_failed, fetch_error = os.time(), nil, nil
      self.fetch_failed, self.fetch_error = nil, nil
      list(true)
    end):fail(function(err)
      fetch_failed, fetch_error = os.time(), err
      self.fetch_failed, self.fetch_error = fetch_failed, fetch_error
      -- remember it even if listing fails as well
      if data then
        data.fetch_failed, data.fetch_error = fetch_failed, fetch_error
        cache.save(config.plugins.plugin_manager.cache_file, data)
      end
      list(false)
    end)
  else
    list(false)
  end
  return prom
end


-- Provides the listing, only running lpm if the cache can't be used.
function PluginManager:load(options)
  options = options or {}
  local current = fingerprint()
  local function fetch_due(updated, failed)
    local settings = config.plugins.plugin_manager
    if failed and os.time() - failed < settings.retry_delay then return false end
    return not updated or os.time() - updated >= settings.cache_ttl
  end

  if self.addons and self.fingerprint == current and not fetch_due(self.last_refresh, self.fetch_failed) then
    return Promise.new():resolve(self.addons)
  end
  local data = read_cache()
  local due = not data or fetch_due(data.updated, data.fetch_failed)
  if data then
    if not due and data.fingerprint == current and pcall(self.apply_listing, self, data) then
      return Promise.new():resolve(self.addons)
    end
    -- there is something to show while lpm runs
    if not self.plugins then pcall(self.apply_listing, self, data) end
  end
  return self:refresh(common.merge(options, { force = due }))
end


function PluginManager:upgrade(options)
  local prom = Promise.new()
  local function fail(err)
    self:invalidate()
    prom:reject(err)
  end
  run({ "update" }, options):done(function()
    run({ "upgrade" }, options):done(function()
      self:invalidate(os.time())
      self:refresh(options):forward(prom)
    end):fail(fail)
  end):fail(fail)
  return prom
end



function PluginManager:purge(options)
  return run({ "purge" }, options):done(function()
    self:invalidate()
  end)
end


function PluginManager:get_addons(options)
  return self:load(options)
end

local function run_stateful_plugin_command(plugin_manager, cmd, args, options)
  local promise = Promise.new()
  run({ cmd, table.unpack(args) }, options):done(function(result)
    plugin_manager:invalidate()
    if (options.restart == nil and config.plugins.plugin_manager.restart_on_change) or options.restart then
      command.perform("core:restart")
    else
      plugin_manager:refresh({ progress = options.progress }):forward(promise)
    end
  end):fail(function(arg)
    plugin_manager:invalidate()
    promise:reject(arg)
  end)
  return promise
end


function PluginManager:install(addon, options) return run_stateful_plugin_command(self, "install", { addon.id .. (addon.version and (":" .. addon.version) or "") }, options) end
function PluginManager:reinstall(addon, options) return run_stateful_plugin_command(self, "install", { addon.id .. (addon.version and (":" .. addon.version) or ""), "--reinstall" }, options) end
function PluginManager:uninstall(addon, options) return run_stateful_plugin_command(self, "uninstall", { addon.id }, options) end
function PluginManager:unstub(addon, options)
  local promise = Promise.new()
  local function available() return addon.path and system.get_file_info(addon.path) end
  local function fail(message)
    core.error("%s", message)
    promise:reject(message)
  end
  if available() then
    promise:resolve(addon)
  else
    run({ "unstub", addon.id }, options):done(function(result)
      -- lpm succeeds even if it could not reach the addon's repository
      local ok, unstubbed_addon = pcall(function() return json.decode(result).addons[1] end)
      if ok and unstubbed_addon then
        for k,v in pairs(unstubbed_addon) do addon[k] = v end
      end
      if available() then
        promise:resolve(addon)
      else
        fail("Unable to fetch the source of " .. addon.id)
      end
    end):fail(function(arg) promise:reject(arg) end)
  end
  return promise
end


-- Without a version, resolves to the latest compatible one.
function PluginManager:get_addon(name_and_version, options)
  local promise = Promise.new()
  self:load(options):done(function()
    local name, version = name_and_version:match("^([^:]*):(.*)$")
    name = name or name_and_version
    local match
    for _, plugin in ipairs(self.plugins) do
      if plugin.id == name and (not match or plugin.type == "plugin") then match = plugin end
    end
    if match then
      local addon = match.latest or match.entry
      if version and version ~= addon.version then
        addon = nil
        for _, entry in ipairs(self.addons) do
          if entry.id == name and entry.version == version and entry.repository then addon = entry end
        end
      end
      if addon then return promise:resolve(addon) end
    end
    promise:reject()
  end):fail(function(arg) promise:reject(arg) end)
  return promise
end

function PluginManager:find_plugin(id, type)
  for _, plugin in ipairs(self.plugins or {}) do
    if plugin.id == id and (not type or plugin.type == type) then return plugin end
  end
end

-- Asks before doing anything which loses files that can't be installed again.
function PluginManager:confirm(action, plugin, fn)
  local message
  if plugin and action == "install" and plugin.status == "differs" then
    message = "Your copy of " .. plugin.id .. " differs from the catalog and will be overwritten. Continue?"
  elseif plugin and action == "uninstall" then
    if plugin.bundled then
      message = plugin.id .. " is bundled with Lite XL, uninstalling removes the bundled files too. Continue?"
    elseif plugin.status == "differs" or plugin.status == "orphan" then
      message = "Your copy of " .. plugin.id .. " is not in the catalog and will be deleted. Continue?"
    end
  end
  if not message then return fn() end
  core.nag_view:show("Plugin Manager", message, {
    { font = style.font, text = "Yes" },
    { font = style.font, text = "No", default_yes = true, default_no = true }
  }, function(item)
    if item.text == "Yes" then fn() end
  end)
end

PluginManager.promise = Promise
PluginManager.view = require "plugins.plugin_manager.plugin_view"

-- This will be significantly simplified when the plugin loading monolith is broken up a bit.
if config.plugins.plugin_manager.addons then
  local target_plugin_directory = config.plugins.plugin_manger.adddon_directory or (USERDIR .. PATHSEP .. "projects" .. PATHSEP .. common.basename(system.absolute_path(".")))

  local mod_version_regex =
    regex.compile([[--.*mod-version:(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:$|\s)]])
  local function get_plugin_details(filename)
    local info = system.get_file_info(filename)
    if info ~= nil and info.type == "dir" then
      filename = filename .. PATHSEP .. "init.lua"
      info = system.get_file_info(filename)
    end
    if not info or not filename:match("%.lua$") then return false end
    local f = io.open(filename, "r")
    if not f then return false end
    local priority = false
    local version_match = false
    local major, minor, patch

    for line in f:lines() do
      if not version_match then
        local _major, _minor, _patch = mod_version_regex:match(line)
        if _major then
          _major = tonumber(_major) or 0
          _minor = tonumber(_minor) or 0
          _patch = tonumber(_patch) or 0
          major, minor, patch = _major, _minor, _patch

          version_match = major == MOD_VERSION_MAJOR
          if version_match then
            version_match = minor <= MOD_VERSION_MINOR
          end
          if version_match then
            version_match = patch <= MOD_VERSION_PATCH
          end
        end
      end

      if not priority then
        priority = line:match('%-%-.*%f[%a]priority%s*:%s*(%d+)')
        if priority then priority = tonumber(priority) end
      end

      if version_match then
        break
      end
    end
    f:close()
    return true, {
      version_match = version_match,
      version = major and {major, minor, patch} or {},
      priority = priority or 100
    }
  end

  local function replace_string(str, text, replace)
    local offset = 1
    local result = ""
    while true do
      local s,e = str:find(text, offset, true)
      if s then
        result = result .. str:sub(offset, s - 1) .. replace
        offset = e + 1
      else
        result = result .. str:sub(offset)
        break
      end
    end
    return result
  end

  local function lpm_load_plugins()
    package.cpath = replace_string(package.cpath, USERDIR, target_plugin_directory)
    package.path = replace_string(package.path, USERDIR, target_plugin_directory)

    local no_errors = true
    local refused_list = {
      userdir = {dir = target_plugin_directory, plugins = {}}
    }
    local files, ordered = {}, {}
    for _, root_dir in ipairs {target_plugin_directory} do
      local plugin_dir = root_dir .. PATHSEP .. "plugins"
      for _, filename in ipairs(system.list_dir(plugin_dir) or {}) do
        if not files[filename] then
          table.insert(
            ordered, {file = filename}
          )
        end
        -- user plugins will always replace system plugins
        files[filename] = plugin_dir
      end
    end

    for _, plugin in ipairs(ordered) do
      local dir = files[plugin.file]
      local name = plugin.file:match("(.-)%.lua$") or plugin.file
      local is_lua_file, details = get_plugin_details(dir .. PATHSEP .. plugin.file)

      plugin.valid = is_lua_file
      plugin.name = name
      plugin.dir = dir
      plugin.priority = details and details.priority or 100
      plugin.version_match = details and details.version_match or false
      plugin.version = details and details.version or {}
      plugin.version_string = #plugin.version > 0 and table.concat(plugin.version, ".") or "unknown"
    end

    -- sort by priority or name for plugins that have same priority
    table.sort(ordered, function(a, b)
      if a.priority ~= b.priority then
        return a.priority < b.priority
      end
      return a.name < b.name
    end)

    local load_start = system.get_time()
    for _, plugin in ipairs(ordered) do
      if plugin.valid then
        if not config.skip_plugins_version and not plugin.version_match then
          core.log_quiet(
            "Version mismatch for plugin %q[%s] from %s",
            plugin.name,
            plugin.version_string,
            plugin.dir
          )
          local rlist = plugin.dir:find(USERDIR, 1, true) == 1
            and 'userdir' or 'datadir'
          local list = refused_list[rlist].plugins
          table.insert(list, plugin)
        elseif config.plugins[plugin.name] ~= false then
          local start = system.get_time()
          local ok, loaded_plugin = core.try(require, "plugins." .. plugin.name)
          if ok then
            local plugin_version = ""
            if plugin.version_string ~= MOD_VERSION_STRING then
              plugin_version = "["..plugin.version_string.."]"
            end
            core.log_quiet(
              "Loaded plugin %q%s from %s in %.1fms",
              plugin.name,
              plugin_version,
              plugin.dir,
              (system.get_time() - start) * 1000
            )
          end
          if not ok then
            no_errors = false
          elseif config.plugins[plugin.name].onload then
            core.try(config.plugins[plugin.name].onload, loaded_plugin)
          end
        end
      end
    end
    core.log_quiet(
      "Loaded all managed plugins in %.1fms",
      (system.get_time() - load_start) * 1000
    )
    return no_errors, refused_list
  end

  local addons = {}
  local added_addons = {}
  for i,v in ipairs(config.plugins.plugin_manager.addons) do
    if type(v) == 'table' then
      local string = ""
      if v.remote then
        string = v.remote
        if v.commit or v.branch then
          string = string .. ":" .. (v.commit or v.branch)
        end
        string = string .. "@"
      end
      if not v.id then error("requires config.plugin_manager.addons entries to have an id") end
      string = string .. v.id
      if v.version then string = string .. ":" .. v.version end
      table.insert(addons, string)
      added_addons[v.id] = true
    else
      table.insert(addons, v)
      added_addons[v] = true
    end
  end
  local plugins = system.list_dir(USERDIR .. PATHSEP .. "plugins")
  run({ "apply", table.unpack(addons), }, { userdir = target_plugin_directory }):done(function(status)
    if json.decode(status)["changed"] then command.perform("core:restart") end 
  end)
  lpm_load_plugins()
  local old_configs = {}
  for i,v in ipairs(plugins or {}) do
    local id = v:gsub("%.lua$", "")
    if config.plugins[id] ~= false and id ~= "plugin_manager" and not added_addons[id] then
      old_configs[id] = config.plugins[id]
      config.plugins[id] = false
    end
  end
end


command.add(nil, {
  ["plugin-manager:install"] = function()
    PluginManager:load({ progress = PluginManager.view.progress_callback })
    core.command_view:enter("Enter plugin name", {
      submit = function(name)
        PluginManager:get_addon(name, { progress = PluginManager.view.progress_callback }):done(function(addon)
          local plugin = PluginManager:find_plugin(addon.id, addon.type)
          PluginManager:confirm("install", plugin, function()
            core.log("Attempting to install plugin " .. name .. "...")
            PluginManager:install(addon, { progress = PluginManager.view.progress_callback }):done(function()
              core.log("Successfully installed plugin " .. addon.id .. ".")
            end)
          end)
        end):fail(function(err)
          if err then
            core.error("%s", "Unable to list plugins: " .. err)
          else
            core.error("%s", "Unknown plugin " .. name .. ".")
          end
        end)
      end,
      suggest = function(text)
        local items = {}
        for _, plugin in ipairs(PluginManager.plugins or {}) do
          if plugin.can_install then
            table.insert(items, plugin.id .. ":" .. plugin.latest_version)
          end
        end
        return common.fuzzy_match(items, text)
      end
    })
  end,
  ["plugin-manager:uninstall"] = function()
    PluginManager:load({ progress = PluginManager.view.progress_callback })
    core.command_view:enter("Enter plugin name", {
      submit = function(name)
        PluginManager:get_addon(name, { progress = PluginManager.view.progress_callback }):done(function(addon)
          local plugin = PluginManager:find_plugin(addon.id, addon.type)
          PluginManager:confirm("uninstall", plugin, function()
            core.log("Attempting to uninstall plugin " .. addon.id .. "...")
            PluginManager:uninstall(addon, { progress = PluginManager.view.progress_callback }):done(function()
              core.log("Successfully uninstalled plugin " .. addon.id .. ".")
            end)
          end)
        end):fail(function(err)
          if err then
            core.error("%s", "Unable to list plugins: " .. err)
          else
            core.error("%s", "Unknown plugin " .. name .. ".")
          end
        end)
      end,
      suggest = function(text)
        local items = {}
        for _, plugin in ipairs(PluginManager.plugins or {}) do
          if plugin.can_uninstall then table.insert(items, plugin.id) end
        end
        return common.fuzzy_match(items, text)
      end
    })
  end,
  ["plugin-manager:add-repository"] = function()
    core.command_view:enter("Enter repository url",
      function(url)
        PluginManager:add(url):done(function()
          core.log("Successfully added repository " .. url .. ".")
        end)
      end
    )
  end,
  ["plugin-manager:remove-repository"] = function()
    PluginManager:load({ progress = PluginManager.view.progress_callback })
    core.command_view:enter("Enter repository url",
      function(url)
        PluginManager:remove(url):done(function()
          core.log("Successfully removed repository " .. url .. ".")
        end)
      end,
      function(text)
        local items = {}
        if PluginManager.repositories then
          for i,v in ipairs(PluginManager.repositories) do
            table.insert(items, v.remote .. ":" .. (v.commit or v.branch))
          end
        end
        return common.fuzzy_match(items, text)
      end
    )
  end,
  ["plugin-manager:refresh"] = function() PluginManager:refresh({ progress = PluginManager.view.progress_callback, force = true }):done(function()
    if PluginManager.fetch_error then
      core.error("%s", "Listed plugins, but the repositories could not be fetched: " .. PluginManager.fetch_error)
    else
      core.log("Successfully refreshed plugin listing.")
    end
  end) end,
  ["plugin-manager:upgrade"] = function() PluginManager:upgrade({ progress = PluginManager.view.progress_callback }):done(function() core.log("Successfully upgraded installed plugins.") end) end,
  ["plugin-manager:purge"] = function() PluginManager:purge({ progress = PluginManager.view.progress_callback }):done(function() core.log("Successfully purged lpm directory.") end) end,
  ["plugin-manager:show"] = function()
    local node = core.root_view:get_active_node_default()
    node:add_view(PluginManager.view(PluginManager))
  end,
})

if pcall(require, "plugins.terminal") then
  local terminal = require "plugins.terminal"
  command.add(nil, {
    ["plugin-manager:open-session"] = function()
      local arguments = { "-", "--userdir=" .. USERDIR }
      for i,v in ipairs(default_arguments) do table.insert(arguments, v) end
      local tv = terminal.class(common.merge(config.plugins.terminal, {
        shell = config.plugins.plugin_manager.lpm_binary_path,
        arguments = arguments
      }))
      core.root_view:get_active_node_default():add_view(tv)
    end
  })
end

return PluginManager
