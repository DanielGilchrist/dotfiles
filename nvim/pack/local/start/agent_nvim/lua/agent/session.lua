local config = require("agent.config")
local is = require("utils.is")

---@class AgentWorktrees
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

--- The main worktree, never a nested one, so `agent` puts a new worktree
--- under ~/worktrees/<repo>/<name> instead of nesting it under whichever
--- worktree it was spawned from.
---@return string | nil
function M.main_repo_root()
  local res = vim.system({ "git", "worktree", "list", "--porcelain" }, { text = true }):wait()
  if res.code ~= 0 then return nil end
  return (res.stdout or ""):match("^worktree ([^\n]+)")
end

---@param cwd string
---@return string | nil
function M.cwd_branch(cwd)
  local rest = vim.fs.relpath(config.worktrees_dir, cwd)
  if not rest then return nil end
  local _, branch = rest:match("([^/]+)/([^/]+)")
  return branch
end

---@param name string
---@return string | nil
function M.worktree_cwd(name)
  for entry, kind in vim.fs.dir(config.worktrees_dir) do
    if kind == "directory" then
      local candidate = config.worktrees_dir .. "/" .. entry .. "/" .. name
      if is.directory(candidate) then return candidate end
    end
  end
  return nil
end

return M
