
local core = require "core"
local style = require "core.style"
local common = require "core.common"
local config = require "core.config"
local command = require "core.command"
local json = require "libraries.json"
local View = require "core.view"
local cache = require "plugins.plugin_manager.cache"
local keymap = require "core.keymap"
local RootView = require "core.rootview"
local ContextMenu = require "core.contextmenu"

local PluginView = View:extend()


local function join(joiner, t)
  local s = ""
  for i,v in ipairs(t) do if i > 1 then s = s .. joiner end s = s .. v end
  return s
end


local plugin_view = nil
PluginView.menu = ContextMenu()

local FILTERS = { "filter_text", "filter_type", "filter_status" }

function PluginView:new()
  PluginView.super.new(self)
  self.scrollable = true
  self.progress = nil
  self.plugin_table_columns = { "Name", "Version", "Latest", "Type", "Status", "Tags", "Author", "Description" }
  self.hovered_plugin = nil
  self.hovered_plugin_idx = nil
  self.selected_plugin = nil
  self.selected_plugin_idx = nil
  self.initialized = false
  self.pending = 0
  self.error = nil
  self:load_filters()
  self.plugin_manager = require "plugins.plugin_manager"
  self.sort = { asc = true, column = 1 }
  self.progress_callback = function(progress)
    self.progress = progress
    core.redraw = true
  end
  self:refresh()
  plugin_view = self
end

function PluginView:load_filters()
  local state = cache.load(config.plugins.plugin_manager.state_file) or {}
  for _, field in ipairs(FILTERS) do
    self[field] = type(state[field]) == "string" and state[field] or nil
  end
end


function PluginView:save_filters()
  local state = {}
  for _, field in ipairs(FILTERS) do state[field] = self[field] end
  cache.save(config.plugins.plugin_manager.state_file, state)
end


local function get_status_text(plugin)
  return plugin.differs and (plugin.status .. ", differs") or plugin.status
end

local function get_plugin_text(plugin)
  return plugin.name, (plugin.status == "core" and VERSION or plugin.installed_version or ""),
    plugin.latest_version or "", plugin.type, get_status_text(plugin), join(", ", plugin.tags),
    plugin.author or "unknown", plugin.description or ""
end

-- "local" matches everything which is present on this machine
local function matches_status(plugin, status)
  if status == "local" then
    return plugin.status ~= "available" and plugin.status ~= "incompatible"
  end
  return plugin.status == status
end

local function get_line_height()
  return style.font:get_height() + style.padding.y
end

local function format_age(time)
  if not time then return "never updated" end
  local minutes = math.floor((os.time() - time) / 60)
  if minutes < 60 then return "updated " .. minutes .. "m ago" end
  if minutes < 48 * 60 then return "updated " .. math.floor(minutes / 60) .. "h ago" end
  return "updated " .. math.floor(minutes / (24 * 60)) .. "d ago"
end


function PluginView:get_name()
  return "Plugin Manager"
end


local root_view_update = RootView.update
function RootView:update(...)
  root_view_update(self, ...)
  PluginView.menu:update()
end


local root_view_draw = RootView.draw
function RootView:draw(...)
  root_view_draw(self, ...)
  PluginView.menu:draw()
end


local root_view_on_mouse_moved = RootView.on_mouse_moved
function RootView:on_mouse_moved(...)
  if PluginView.menu:on_mouse_moved(...) then return end
  return root_view_on_mouse_moved(self, ...)
end


local on_view_mouse_pressed = RootView.on_view_mouse_pressed
function RootView.on_view_mouse_pressed(button, x, y, clicks)
  local handled = PluginView.menu:on_mouse_pressed(button, x, y, clicks)
  return handled or on_view_mouse_pressed(button, x, y, clicks)
end


function PluginView:on_mouse_pressed(button, mx, my, clicks)
  if PluginView.super.on_mouse_pressed(self, button, mx, my, clicks) then return true end
  local lh = get_line_height()
  local x = self:get_content_offset() + style.padding.x

  if not self.widths then return false end
  -- the summary line is above the column headers
  local column_headers_y = self.position.y + lh

  if my > column_headers_y and my <= column_headers_y + lh then
    for i, _ in ipairs(self.plugin_table_columns) do
      if mx > x and mx <= x + self.widths[i] then
        if i == self.sort.column then self.sort.asc = not self.sort.asc else self.sort.asc = true end
        self.sort.column = i
        self:rebuild()
        return true
      end
      x = x + self.widths[i] + style.padding.x
    end
  end
  return false
end


function PluginView:on_mouse_moved(x, y, dx, dy)
  PluginView.super.on_mouse_moved(self, x, y, dx, dy)
  if self.initialized then
    local lh = get_line_height()
    local offset = math.floor((y - self.position.y - lh + self.scroll.y) / lh)
    self.hovered_plugin = offset > 0 and self:get_sorted_plugins()[offset]
    self.hovered_plugin_idx = offset > 0 and offset
  end
end


-- Applies filters and sorting to the listing, without running lpm.
function PluginView:rebuild()
  if not self.plugin_manager.plugins then return end
  self.initialized = true
  self.widths = {}
  self.sorted_plugins = {}
  for i,v in ipairs(self.plugin_table_columns) do
    table.insert(self.widths, style.font:get_width(v))
  end
  local filter = self.filter_text and string.ulower(self.filter_text)
  for i, plugin in ipairs(self:get_plugins()) do
    local t = { get_plugin_text(plugin) }
    for j = 1, #self.widths do
      self.widths[j] = math.max(style.font:get_width(t[j] or ""), self.widths[j])
    end
    if not filter or filter == "" or string.ulower(t[1]):ufind(filter, 1, true) then
      table.insert(self.sorted_plugins, plugin)
      self.sorted_plugins[plugin] = t
    end
  end
  local column = self.sort.column
  table.sort(self.sorted_plugins, function(a, b)
    local va, vb = string.ulower(self.sorted_plugins[a][column] or ""), string.ulower(self.sorted_plugins[b][column] or "")
    if va == vb then return a.id < b.id end
    if self.sort.asc then return va < vb else return va > vb end
  end)
  local max = 0
  for i, v in ipairs(self.widths) do max = max + v end
  self.max_width = max + style.padding.x * #self.widths
  self.selected_plugin, self.selected_plugin_idx, self.hovered_plugin, self.hovered_plugin_idx = nil, nil, nil, nil
  core.redraw = true
end


-- Shows the view as busy until the promise settles, whichever way it does.
function PluginView:track(promise, keep_listing)
  self.pending = self.pending + 1
  self.loading = true
  self.error = nil
  local function finish(err)
    self.pending = self.pending - 1
    self.loading = self.pending > 0
    if not self.loading then self.progress = nil end
    self.initialized = true
    if err then self.error = tostring(err) end
    if not keep_listing then self:rebuild() end
    core.redraw = true
  end
  promise:done(function() finish() end):fail(function(err) finish(err or "unknown error") end)
  return promise
end


-- With `force`, the repositories are fetched again, otherwise the cache is used
-- while it is valid.
function PluginView:refresh(force)
  local options = { progress = self.progress_callback, force = force }
  local promise = self:track(force and self.plugin_manager:refresh(options) or self.plugin_manager:load(options))
  -- show what is already known while lpm runs
  self:rebuild()
  return promise
end


-- The plugins matching the type and status filters.
function PluginView:get_plugins()
  local plugins = {}
  for _, plugin in ipairs(self.plugin_manager.plugins or {}) do
    local type_matches, status_matches
    if self.filter_type then
      type_matches = plugin.type == self.filter_type
    else
      type_matches = plugin.type ~= "library" or config.plugins.plugin_manager.show_libraries
    end
    if self.filter_status then
      status_matches = matches_status(plugin, self.filter_status)
    else
      status_matches = plugin.status ~= "incompatible"
    end
    if type_matches and status_matches then table.insert(plugins, plugin) end
  end
  return plugins
end


function PluginView:get_sorted_plugins()
  return self.sorted_plugins or {}
end


function PluginView:get_table_content_offset()
  return 2 * get_line_height()
end


function PluginView:get_scrollable_size()
  if not self.initialized then return math.huge end
  local th = style.font:get_height() + style.padding.y
  return (th * #self:get_sorted_plugins()) + self:get_table_content_offset()
end


local function mul(color1, color2)
  return { color1[1] * color2[1] / 255, color1[2] * color2[2] / 255, color1[3] * color2[3] / 255, color1[4] * color2[4] / 255 }
end

function PluginView:get_h_scrollable_size()
  return self.max_width or 0
end

local function draw_loading_bar(x, y, width, height, percent)
  renderer.draw_rect(x, y, width, height, style.line_highlight)
  renderer.draw_rect(x, y, width * (percent or 0), height, style.caret)
end

function PluginView:draw_loading_screen(label, percent)
  common.draw_text(style.big_font, style.dim, "Loading...", "center", self.position.x, self.position.y, self.size.x, self.size.y)
  local width = self.size.x / 2
  local offset_y = self.size.y / 2
  if label or percent then
    local th = style.font:get_height()
    local lh = th + style.padding.y
    common.draw_text(style.font, style.dim, label, "center", self.position.x, self.position.y + offset_y + lh, self.size.x, lh)
    draw_loading_bar(self.position.x + (self.size.x / 2) - (width / 2), self.position.y + self.size.y / 2 + (lh * 2), width, lh, percent)
  end
end

function PluginView:draw()
  self:draw_background(style.background)
  local th = style.font:get_height()
  local lh = th + style.padding.y

  local error_color = style.error or style.warn
  if not self.widths and self.error and not self.loading then
    common.draw_text(style.font, error_color, "Unable to list plugins: " .. self.error:match("[^\n]*"), "center", self.position.x, self.position.y, self.size.x, self.size.y)
    common.draw_text(style.font, style.dim, "Press ctrl+r to retry, see the log for details", "center", self.position.x, self.position.y + lh, self.size.x, self.size.y)
    return
  end

  if not self.initialized or not self.widths then
    return self:draw_loading_screen(self.progress and self.progress.label, self.progress and self.progress.percent)
  end

  local header_x, header_y = self.position.x + style.padding.x, self.position.y
  local sorted_plugins = self:get_sorted_plugins()
  local color = style.dim
  -- pairs of text and color, so that the filters which are set stand out
  local summary = {}
  local function add(text, text_color)
    table.insert(summary, { text, text_color or color })
  end
  local problem = self.error or (self.plugin_manager.fetch_error and ("could not fetch repositories: " .. self.plugin_manager.fetch_error))
  if problem then
    color = error_color
    add("Error: " .. problem:match("[^\n]*") .. "  (ctrl+r to retry)  |  ")
  end
  add(string.format("%d of %d shown  |  type: ", #sorted_plugins, #(self.plugin_manager.plugins or {})))
  add(self.filter_type or "all", self.filter_type and style.caret)
  add(" (ctrl+t)  |  status: ")
  add(self.filter_status or "all", self.filter_status and style.caret)
  add(" (ctrl+s)")
  if self.filter_text and self.filter_text ~= "" then
    add("  |  name: ")
    add(string.format("%q", self.filter_text), style.caret)
  end
  add("  |  catalog " .. format_age(self.plugin_manager.last_refresh) .. " (ctrl+r)")
  if self.loading then add("  |  refreshing...") end
  local summary_x = header_x
  for _, part in ipairs(summary) do
    summary_x = common.draw_text(style.font, part[2], part[1], "left", summary_x, header_y, self.size.x, lh)
  end
  header_y = header_y + lh

  if not self.widths then return end

  for i, v in ipairs(self.plugin_table_columns) do
    if i == self.sort.column then
      renderer.draw_rect(header_x, header_y + (self.sort.asc and lh - 1 or 0), self.widths[i], 1, style.caret)
    end
    common.draw_text(style.font, style.accent, v, "left", header_x, header_y, self.widths[i], lh)
    header_x = header_x + self.widths[i] + style.padding.x
  end

  local ox, oy = self:get_content_offset()
  oy = oy + self:get_table_content_offset()
  core.push_clip_rect(self.position.x, self.position.y + self:get_table_content_offset(), self.size.x, self.size.y)
  for i, plugin in ipairs(sorted_plugins) do
    local x, y = ox, oy
    if y + lh >= self.position.y and y <= self.position.y + self.size.y then
      if plugin == self.selected_plugin then
        renderer.draw_rect(x, y, self.max_width or self.size.x, lh, style.dim)
      elseif plugin == self.hovered_plugin then
        renderer.draw_rect(x, y, self.max_width or self.size.x, lh, style.line_highlight)
      end
      x = x + style.padding.x
      for j, v in ipairs(sorted_plugins[plugin]) do
        local color = style.text
        if plugin.status == "upgradable" or plugin.status == "differs" or plugin.differs or plugin.status == "core" then
          color = style.warn
        elseif plugin.status == "installed" or plugin.status == "bundled" or plugin.status == "orphan" then
          color = style.good
        elseif plugin.status == "special" then
          color = style.modified
        end
        if self.loading then color = mul(color, style.dim) end
        common.draw_text(style.font, color, v, "left", x, y, self.widths[j], lh)
        x = x + self.widths[j] + style.padding.x
      end
    end
    oy = oy + lh
  end

  if self.loading and self.progress then
    draw_loading_bar(self.position.x, self.position.y, self.size.x, 2, self.progress.percent)
  end

  core.pop_clip_rect()
  PluginView.super.draw_scrollbar(self)
end

-- Runs an action of the manager, and shows the new state once it is done.
function PluginView:run_action(action, addon)
  return self:track(self.plugin_manager[action](self.plugin_manager, addon, { progress = self.progress_callback }))
end

function PluginView:install(plugin)
  self.plugin_manager:confirm("install", plugin, function()
    self:run_action("install", plugin.latest)
  end)
end

function PluginView:uninstall(plugin)
  self.plugin_manager:confirm("uninstall", plugin, function()
    self:run_action("uninstall", plugin.entry)
  end)
end


function PluginView:unstub(plugin)
  return self:track(self.plugin_manager:unstub(plugin.entry, { progress = self.progress_callback }), true)
end

function PluginView:reinstall(plugin)
  return self:run_action("reinstall", plugin.entry)
end


function PluginView:upgrade()
  return self:track(self.plugin_manager:upgrade({ progress = self.progress_callback }))
end

local function choose_filter(label, field, values)
  local counts, items = {}, { "all" }
  for _, plugin in ipairs(plugin_view.plugin_manager.plugins or {}) do
    for _, value in ipairs(values(plugin)) do
      if not counts[value] then
        counts[value] = 0
        table.insert(items, value)
      end
      counts[value] = counts[value] + 1
    end
  end
  table.sort(items, function(a, b)
    if a == "all" or b == "all" then return a == "all" and b ~= "all" end
    return a < b
  end)
  core.command_view:enter(label, {
    submit = function(text, item)
      local value = item and item.text or text
      plugin_view[field] = value ~= "all" and value ~= "" and value or nil
      plugin_view.scroll.to.y = 0
      plugin_view:rebuild()
      plugin_view:save_filters()
    end,
    suggest = function(text)
      local suggestions = {}
      for _, value in ipairs(text == "" and items or common.fuzzy_match(items, text)) do
        table.insert(suggestions, { text = value, info = counts[value] and tostring(counts[value]) or "" })
      end
      return suggestions
    end
  })
end

local function scroll_to_index(idx)
  local lh = style.font:get_height() + style.padding.y
  plugin_view.scroll.to.y = math.max(idx * lh - plugin_view.size.y / 2, 0)
end

command.add(PluginView, {
  ["plugin-manager:select"] = function(x, y)
    plugin_view.selected_plugin, plugin_view.selected_plugin_idx = plugin_view.hovered_plugin, plugin_view.hovered_plugin_idx
  end,
  ["plugin-manager:select-prev"] = function()
    local plugins = plugin_view:get_sorted_plugins()
    plugin_view.selected_plugin_idx = common.clamp((plugin_view.selected_plugin_idx or 0) - 1, 1, #plugins)
    plugin_view.selected_plugin = plugins[plugin_view.selected_plugin_idx]
    scroll_to_index(plugin_view.selected_plugin_idx)
  end,
  ["plugin-manager:select-next"] = function()
    local plugins = plugin_view:get_sorted_plugins()
    plugin_view.selected_plugin_idx = common.clamp((plugin_view.selected_plugin_idx or 0) + 1, 1, #plugins)
    plugin_view.selected_plugin = plugins[plugin_view.selected_plugin_idx]
    scroll_to_index(plugin_view.selected_plugin_idx)
  end,
  ["plugin-manager:find"] = function()
    local plugin_names = {}
    local plugins = plugin_view:get_plugins()
    for i,v in ipairs(plugins) do
      table.insert(plugin_names, v.id)
    end
    table.sort(plugin_names)
    core.command_view:enter("Find Plugin", {
      submit = function(value)
        plugin_view.filter_text = nil
        plugin_view:rebuild()
        plugin_view:save_filters()
        local plugins = plugin_view:get_sorted_plugins()
        for i,v in ipairs(plugins) do
          if v.id == value then
            plugin_view.selected_plugin_idx = i
            plugin_view.selected_plugin = v
            return scroll_to_index(plugin_view.selected_plugin_idx)
          end
        end
      end,
      suggest = function(value)
        return common.fuzzy_match(plugin_names, value)
      end
    })
  end,
  ["plugin-manager:filter"] = function()
    local function on_filter(value)
      plugin_view.filter_text = value
      plugin_view:rebuild()
      return {}
    end
    core.command_view:enter("Filter Plugins", {
      submit = function(value)
        on_filter(value)
        plugin_view:save_filters()
      end,
      -- the filter stays applied when leaving with escape
      cancel = function() plugin_view:save_filters() end,
      suggest = on_filter,
      text = plugin_view.filter_text or "",
      select_text = true
    })
  end,
  ["plugin-manager:filter-type"] = function()
    choose_filter("Show Type", "filter_type", function(plugin) return { plugin.type } end)
  end,
  ["plugin-manager:filter-status"] = function()
    choose_filter("Show Status", "filter_status", function(plugin)
      local values = { plugin.status }
      if matches_status(plugin, "local") then table.insert(values, "local") end
      return values
    end)
  end,
  ["plugin-manager:clear-filter"] = function()
    plugin_view.filter_text, plugin_view.filter_type, plugin_view.filter_status = nil, nil, nil
    plugin_view:rebuild()
    plugin_view:save_filters()
  end,
  ["plugin-manager:scroll-page-up"] = function()
    plugin_view.scroll.to.y = math.max(plugin_view.scroll.y - plugin_view.size.y, 0)
  end,
  ["plugin-manager:scroll-page-down"] = function()
    plugin_view.scroll.to.y = math.min(plugin_view.scroll.y + plugin_view.size.y, plugin_view:get_scrollable_size())
  end,
  ["plugin-manager:scroll-page-top"] = function()
    plugin_view.scroll.to.y = 0
  end,
  ["plugin-manager:scroll-page-bottom"] = function()
    plugin_view.scroll.to.y = plugin_view:get_scrollable_size()
  end,
  ["plugin-manager:refresh-all"] = function() -- Separate command from `refresh`, because we want to only have the keycombo be valid on the plugin view screen.
    plugin_view:refresh(true):done(function()
      if not plugin_view.plugin_manager.fetch_error then core.log("Successfully refreshed plugin listing.") end
    end)
  end,
  ["plugin-manager:upgrade-all"] = function()
    plugin_view:upgrade():done(function() core.log("Successfully upgraded installed plugins.") end)
  end
})
local function when(which, predicate)
  return function()
    local plugin = core.active_view and core.active_view:is(PluginView) and plugin_view[which]
    return plugin and predicate(plugin) or false
  end
end

local function can_install(plugin) return plugin.can_install end
local function can_uninstall(plugin) return plugin.can_uninstall end
local function can_reinstall(plugin) return plugin.status == "installed" or plugin.status == "upgradable" end

command.add(when("selected_plugin", can_install), {
  ["plugin-manager:install-selected"] = function() plugin_view:install(plugin_view.selected_plugin) end
})
command.add(when("hovered_plugin", can_install), {
  ["plugin-manager:install-hovered"] = function() plugin_view:install(plugin_view.hovered_plugin) end
})
command.add(when("selected_plugin", can_uninstall), {
  ["plugin-manager:uninstall-selected"] = function() plugin_view:uninstall(plugin_view.selected_plugin) end
})
command.add(when("hovered_plugin", can_uninstall), {
  ["plugin-manager:uninstall-hovered"] = function() plugin_view:uninstall(plugin_view.hovered_plugin) end
})
command.add(when("hovered_plugin", can_reinstall), {
  ["plugin-manager:reinstall-hovered"] = function() plugin_view:reinstall(plugin_view.hovered_plugin) end
})
command.add(function()
  return core.active_view and core.active_view:is(PluginView) and plugin_view.hovered_plugin
end, {
  ["plugin-manager:view-source-hovered"] = function()
    plugin_view:unstub(plugin_view.hovered_plugin):done(function(plugin)
      local opened = false
      for i, path in ipairs({ plugin.path, plugin.path .. PATHSEP .. "init.lua" }) do
        local stat = system.get_file_info(path)
        if stat and stat.type == "file" then
          core.root_view:open_doc(core.open_doc(path))
          opened = true
        end
      end
      if not opened then core.error("Can't find source for plugin.") end
    end)
  end,
  ["plugin-manager:view-readme-hovered"] = function()
    plugin_view:unstub(plugin_view.hovered_plugin):done(function(plugin)
      local opened = false
      local directories = { plugin.path }
      if plugin.repo_path then
        table.insert(directories, plugin.repo_path)
        table.insert(directories, ("" .. plugin.repo_path:gsub(PATHSEP .. "plugins" .. PATHSEP .. plugin.id .. "$", "")))
      end
      for _, directory in ipairs(directories) do
        for i, path in ipairs({ directory .. PATHSEP .. "README.md", directory .. PATHSEP .. "readme.md" }) do
          local stat = system.get_file_info(path)
          if stat and stat.type == "file" then
            core.root_view:open_doc(core.open_doc(path))
            opened = true
          end
        end
      end
      if not opened then core.error("Can't find README for plugin.") end
    end)
  end
})


keymap.add {
  ["up"]          = "plugin-manager:select-prev",
  ["down"]        = "plugin-manager:select-next",
  ["pagedown"]    = "plugin-manager:scroll-page-down",
  ["pageup"]      = "plugin-manager:scroll-page-up",
  ["home"]        = "plugin-manager:scroll-page-top",
  ["end"]         = "plugin-manager:scroll-page-bottom",
  ["lclick"]      = "plugin-manager:select",
  ["ctrl+f"]      = "plugin-manager:filter",
  ["ctrl+t"]      = "plugin-manager:filter-type",
  ["ctrl+s"]      = "plugin-manager:filter-status",
  ["ctrl+r"]      = "plugin-manager:refresh-all",
  ["ctrl+u"]      = "plugin-manager:upgrade-all",
  ["2lclick"]     = { "plugin-manager:install-selected", "plugin-manager:uninstall-selected" },
  ["return"]      = { "plugin-manager:install-selected", "plugin-manager:uninstall-selected" },
  ["escape"]      = "plugin-manager:clear-filter",
}


PluginView.menu:register(function() return core.active_view:is(PluginView) end, {
  { text = "Install", command = "plugin-manager:install-hovered" },
  { text = "Uninstall", command = "plugin-manager:uninstall-hovered" },
  { text = "View Source", command = "plugin-manager:view-source-hovered" },
  { text = "View README", command = "plugin-manager:view-readme-hovered" },
  ContextMenu.DIVIDER,
  { text = "Filter by Type", command = "plugin-manager:filter-type" },
  { text = "Filter by Status", command = "plugin-manager:filter-status" },
  { text = "Clear Filters", command = "plugin-manager:clear-filter" },
  ContextMenu.DIVIDER,
  { text = "Refresh Listing", command = "plugin-manager:refresh-all" },
  { text = "Upgrade All", command = "plugin-manager:upgrade-all" },
})

return PluginView
