local config = require("agent.config")
local is = require("utils.is")

---@class AgentSession
local M = {}

--- Toplevel of whichever worktree cwd is inside — the correct root for
--- attaching a repo/worktree-local session (`<leader>as`), reviewing the
--- worktree's changes, etc. With `path`, the toplevel of the repository
--- holding that file or directory, falling back to cwd when it isn't one.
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

--- MAIN worktree of the current repo — never a nested worktree. Use this
--- when provisioning a new worktree (`<leader>an`) so `agent` namespaces
--- under ~/worktrees/<repo>/<branch> instead of nesting under whichever
--- worktree we happened to spawn from.
---@return string | nil
function M.main_repo_root()
  local res = vim.system({ "git", "worktree", "list", "--porcelain" }, { text = true }):wait()
  if res.code ~= 0 then return nil end
  return (res.stdout or ""):match("^worktree ([^\n]+)")
end

---@return string | nil
function M.cwd_branch()
  local rest = vim.fs.relpath(config.worktrees_dir, vim.fn.getcwd())
  if not rest then return nil end
  local _, branch = rest:match("([^/]+)/([^/]+)")
  return branch
end

---@param name string
---@return string | nil
local function worktree_cwd(name)
  for entry, kind in vim.fs.dir(config.worktrees_dir) do
    if kind == "directory" then
      local candidate = config.worktrees_dir .. "/" .. entry .. "/" .. name
      if is.directory(candidate) then return candidate end
    end
  end
  return nil
end

--- Best-effort lookup of the on-disk cwd for a given session name.
--- For a worktree agent the session name is the branch and the cwd is
--- `~/worktrees/<repo>/<branch>`. Repo sessions (`<leader>as`, named after
--- the repo basename) have no worktree, so fall back to the cwd the host
--- reports for the session's own pane. Nil if neither resolves.
---@param name string
---@return string | nil
function M.session_cwd(name)
  return worktree_cwd(name) or require("agent.host").session_cwd(name)
end

return M
