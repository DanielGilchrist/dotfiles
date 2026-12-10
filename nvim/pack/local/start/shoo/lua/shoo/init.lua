local cmd = require("utils.cmd")

local M = {}

M.purge = function ()
  cmd.run("shoo", { "notification", "purge", "--force" }, cmd.report, { progress = "Purging notifications..." })
end

return M
