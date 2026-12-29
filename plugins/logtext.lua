-- mod-version:3
local core = require "core"
local command = require "core.command"

command.add(nil, {
  ["log:open-as-text"] = function()
    local doc = core.open_doc()
    doc:insert(1, 1, core.get_log())
    -- don't ask to save on close, unless you edit it afterwards
    doc.new_file = false
    doc:clean()
    core.root_view:open_doc(doc)
  end
})