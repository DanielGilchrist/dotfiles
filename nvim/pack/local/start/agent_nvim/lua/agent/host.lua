local session = require("agent.session")
local is = require("utils.is")

--- Whatever runs the sessions, asked through the `agent` command, which
--- routes to the host that owns each session.
---@class AgentHost
local M = {}

---@class agent.Session
---@field name string
---@field cwd  string? The session's worktree, else the directory of its pane, nil when neither exists

---@alias agent.Sessions table<string, agent.Session>

---@class agent.Prepared
---@field name string
---@field cwd  string
---@field cmd  string[] Starts the session in a terminal

local QUICK_MS = 5000
local PROMPT_MS = 15000
local DUMP_MS = 10000
local PREPARE_MS = 120000
local REMOVE_MS = 60000

---@async
---@param args       string[]
---@param timeout_ms integer
---@return string? stdout
---@return string? why
local function agent(args, timeout_ms)
  local cmd = vim.list_extend({ "agent" }, args)
  local ok, res = vim.async.pawait(3, vim.system, cmd, { text = true, timeout = timeout_ms })
  vim.async.await(1, vim.schedule)
  if not ok then return nil, ("couldn't run `agent`: %s"):format((tostring(res):gsub("^[^:]+:%d+: ", ""))) end
  if res.stopped == "timeout" then
    return nil, ("`agent %s` timed out after %ds"):format(args[1], timeout_ms / 1000)
  end
  if res.code ~= 0 then
    local stderr = vim.trim(res.stderr or "")
    return nil, stderr ~= "" and stderr or ("`agent %s` exited with %d"):format(args[1], res.code)
  end
  return res.stdout or ""
end

--- `agents` is the zellij host's multi-pane viewport, not something to attach
--- to from inside nvim, so it is left out.
---@async
---@return agent.Sessions?
---@return string? why
function M.sessions()
  local out, why = agent({ "plugin", "live", "--cwd" }, QUICK_MS)
  if not out then return nil, why end
  ---@type agent.Sessions
  local sessions = {}
  for _, line in ipairs(vim.split(out, "\n", { trimempty = true })) do
    local name, live_cwd = line:match("^([^\t]+)\t?(.*)$")
    if name and name ~= "agents" then
      ---@cast live_cwd string
      sessions[name] = {
        name = name,
        cwd = session.worktree_cwd(name) or (is.directory(live_cwd) and live_cwd or nil)
      }
    end
  end
  return sessions
end

--- `agent prompt` refuses while the agent asks or boots, or when the session
--- isn't running, and says why.
---@async
---@param name string
---@param text string
---@return boolean ok
---@return string? why
function M.send(name, text)
  local out, why = agent({ "prompt", name, "--", text }, PROMPT_MS)
  return out ~= nil, why
end

---@async
---@param name   string
---@param number integer
---@return boolean ok
---@return string? why
function M.choose(name, number)
  local out, why = agent({ "plugin", "choice", name, tostring(number) }, QUICK_MS)
  return out ~= nil, why
end

---@async
---@param name string
---@return string[]? argv
---@return string? why
function M.attach_cmd(name)
  local out, why = agent({ "plugin", "argv", name }, QUICK_MS)
  if not out then return nil, why end
  local argv = vim.split(out, "\n", { trimempty = true })
  if #argv == 0 then return nil, "agent plugin argv printed nothing" end
  return argv
end

---@async
---@param name string
---@return string[]? lines
---@return string? why
function M.scrollback(name)
  local out, why = agent({ "dump", name, "--scrollback", "--plain" }, DUMP_MS)
  if not out then return nil, why end
  return vim.split((out:gsub("%s+$", "")), "\n", { plain = true })
end

--- Prepares the agent (worktree, record, session layout) without starting
--- it, so the session runs in this nvim's own terminal.
---@async
---@param sub  "attach" | "checkout" | "repo"
---@param args string[]
---@param repo string?
---@return agent.Prepared?
---@return string? why
function M.prepare(sub, args, repo)
  local cmd = vim.list_extend({ sub }, args)
  table.insert(cmd, "--headless")
  if repo then vim.list_extend(cmd, { "--repo", repo }) end
  local out, why = agent(cmd, PREPARE_MS)
  if not out then return nil, why end
  local name = out:match("headless_session:([^\n]+)")
  local cwd = out:match("headless_cwd:([^\n]+)")
  local start = out:match("headless_cmd:([^\n]+)")
  if not (name and cwd and start) then
    return nil, ("agent %s --headless printed no command:\n%s"):format(sub, out)
  end
  return {
    name = name,
    cwd = cwd,
    cmd = { "fish", "-c", "cd " .. vim.fn.shellescape(cwd) .. "; and " .. start }
  }
end

--- Removes the session, worktree and branch, discarding unsaved work.
---@async
---@param name string
---@return string? summary
---@return string? why
function M.remove(name)
  local out, why = agent({ "rm", "--force", name }, REMOVE_MS)
  if not out then return nil, why end
  local summary = vim.trim(out)
  return summary ~= "" and summary or ("removed " .. name)
end

return M
