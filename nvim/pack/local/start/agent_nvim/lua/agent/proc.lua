--- Runs programs without blocking the editor.
---@class AgentProc
local M = {}

--- What `vim.system` reports for a process it stopped at its timeout,
--- however that process chose to exit.
local TIMED_OUT = 124

---@class agent.proc.Opts
---@field cwd?       string
---@field timeout_ms integer
---@field raw?       boolean Leaves the output's line endings as they are

---@alias agent.proc.Failure
---| "never ran"
---| "failed"    It ran, and may have done some of its work

---@async
---@param cmd  string[]
---@param opts vim.SystemOpts
---@return_overload vim.SystemCompleted
---@return_overload nil, string why it never ran
local function completed(cmd, opts)
  local spawned, res = vim.async.pawait(3, vim.system, cmd, opts)
  if spawned then return res end
  return nil, tostring(res)
end

--- Returns the program's stdout and stderr when it exits with 0, else why it
--- didn't, its stderr when it printed any, and how it failed. Resumes where the
--- editor's API can be called.
---@async
---@param cmd  string[]
---@param opts agent.proc.Opts
---@return_overload string, string
---@return_overload nil, string, agent.proc.Failure
function M.run(cmd, opts)
  local label = table.concat(cmd, " ", 1, math.min(#cmd, 2))
  local res, failure = completed(cmd, {
    text = not opts.raw,
    cwd = opts.cwd,
    timeout = opts.timeout_ms
  })
  vim.async.await(1, vim.schedule)
  if not res then
    return nil, ("couldn't run `%s`: %s"):format(label, (failure:gsub("^[^:]+:%d+: ", ""))), "never ran"
  end
  if res.code == TIMED_OUT then
    return nil, ("`%s` timed out after %gs"):format(label, opts.timeout_ms / 1000), "failed"
  end
  if res.signal ~= 0 then
    return nil, ("`%s` was killed by signal %d"):format(label, res.signal), "failed"
  end
  if res.code ~= 0 then
    local stderr = vim.trim(res.stderr or "")
    return nil, stderr ~= "" and stderr or ("`%s` exited with %d"):format(label, res.code), "failed"
  end
  return res.stdout or "", res.stderr or ""
end

return M
