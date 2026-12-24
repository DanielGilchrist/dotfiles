--- The real unified.nvim, set up as in the config.
vim.opt.runtimepath:append("~/.local/share/nvim/lazy/unified.nvim")
local plugin = require("plugins.unified")
plugin.config(nil, plugin.opts)

local M = {}

---@param buf integer
---@return integer how many marks the comparison has in `buf`
function M.marks(buf)
  return #vim.api.nvim_buf_get_extmarks(buf, require("unified.config").ns_id, 0, -1, {})
end

---@return string the revision compared with
function M.base()
  return require("unified.state").get_commit_base()
end

return M
