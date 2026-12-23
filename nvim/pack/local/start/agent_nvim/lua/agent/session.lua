local is = require("utils.is")

---@class AgentGitRoot
local M = {}

--- With `path`, the toplevel of the repository holding that file or
--- directory, falling back to cwd when it isn't one.
---@param path? string
---@return string | nil
function M.repo_root(path)
  local dir = vim.fn.getcwd()
  if is.not_empty(path) then
    local candidate = is.directory(path) and path or vim.fs.dirname(path)
    if is.directory(candidate) then dir = candidate end
  end
  local res = vim.system({ "git", "-C", dir, "rev-parse", "--show-toplevel" }, { text = true }):wait()
  if res.code ~= 0 then return nil end
  return vim.trim(res.stdout or "")
end

return M
