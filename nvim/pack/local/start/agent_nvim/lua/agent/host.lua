local proc = require("agent.proc")

--- Whatever runs the sessions, asked through the `agent` command, which
--- routes to the host that owns each session.
---@class AgentHost
local M = {}

---@class agent.Session
---@field name string
---@field cwd  string? The agent's worktree or the repo session's checkout, nil when unknown or gone

---@alias agent.Sessions table<string, agent.Session>

---@class agent.Prepared: agent.Attachable
---@field cwd      string
---@field unlisted true

---@alias agent.Consent
---| "clean"   Remove only what loses no work
---| "discard" Remove it with its uncommitted files and unmerged commits

---@class agent.Removed
---@field kind     "removed"
---@field summary  string
---@field warnings string What couldn't be cleaned up, empty when all of it was

--- The agent is still there because removing it would lose work.
---@class agent.RemovalRefused
---@field kind "refused"
---@field why  string Names what would be lost

---@class agent.RemovalFailed
---@field kind "failed"
---@field why  string

---@alias agent.Outcome
---| "sent"
---| "refused" Nothing was typed
---| "unknown" It may have been typed

local QUICK_MS = 5000
local PROMPT_MS = 15000
local DUMP_MS = 10000
local PREPARE_MS = 120000
local REMOVE_MS = 60000

--- How `agent rm` starts the error that `--force` overrides: when it looks
--- before removing, and when it looks again with the agent stopped.
local REFUSALS = { "Error: refusing to remove ", "Error: would lose work: " }

--- How the errors start that `agent prompt` ends with before it types: the
--- agent asks, boots or has ended, no session of that name answers, or the
--- text can't be a prompt.
local NOTHING_TYPED = { "Error: nothing sent: ", "Error: reaching ", "error: " }

---@async
---@param args       string[]
---@param timeout_ms integer
---@param cwd?       string
---@return_overload string, string
---@return_overload nil, string, agent.proc.Failure
local function agent(args, timeout_ms, cwd)
  return proc.run(vim.list_extend({ "agent" }, args), { timeout_ms = timeout_ms, cwd = cwd })
end

---@param out string
---@return string[]
local function lines_of(out)
  return vim.split(out, "\n", { trimempty = true })
end

---@param path string
---@return string
local function normal(path)
  return vim.fs.normalize(path, { expand_env = false })
end

--- Parses `name<Tab>cwd` lines, whose cwd is empty when the host has none.
---@param out string
---@return agent.Session[]
local function parse_sessions(out)
  local sessions = {}
  for _, line in ipairs(lines_of(out)) do
    local name, cwd = line:match("^([^\t]+)\t(.*)$")
    if name and cwd then table.insert(sessions, { name = name, cwd = cwd ~= "" and normal(cwd) or nil }) end
  end
  return sessions
end

---@param out string
---@return agent.Prepared?
local function parse_prepared(out)
  ---@type string?, string?, string[]
  local name, cwd, cmd = nil, nil, {}
  for _, line in ipairs(lines_of(out)) do
    local key, value = line:match("^headless_(%a+):(.*)$")
    if key == "session" then
      name = value
    elseif key == "cwd" then
      cwd = value
    elseif key == "arg" then
      table.insert(cmd, value)
    end
  end
  if not (name and cwd and #cmd > 0) then return nil end
  return { name = name, cwd = normal(cwd), cmd = cmd, unlisted = true }
end

---@param why    string
---@param starts string[]
---@return boolean
local function has_line_starting(why, starts)
  return vim.iter(lines_of(why)):any(function (line)
    return vim.iter(starts):any(function (start) return vim.startswith(line, start) end)
  end)
end

---@async
---@return_overload agent.Sessions
---@return_overload nil, string
function M.sessions()
  local out, why = agent({ "plugin", "live", "--cwd" }, QUICK_MS)
  if not out then return nil, why end
  ---@type agent.Sessions
  local sessions = {}
  for _, live in ipairs(parse_sessions(out)) do
    live.cwd = live.cwd and vim.uv.fs_realpath(live.cwd)
    sessions[live.name] = live
  end
  return sessions
end

--- The session `dir` belongs to: the one whose cwd contains it, the deepest
--- when a worktree is nested in another session's checkout. Nil when two share
--- that cwd, since either could be meant.
---@param sessions agent.Sessions
---@param dir      string
---@return agent.Session?
function M.containing(sessions, dir)
  ---@type agent.Session?
  local deepest
  local depth = -1
  for _, live in pairs(sessions) do
    if live.cwd and #live.cwd >= depth and vim.fs.relpath(live.cwd, dir) then
      deepest = #live.cwd > depth and live or nil
      depth = #live.cwd
    end
  end
  return deepest
end

--- `agent prompt` types the text and then waits for the session's host to
--- answer, so most errors leave open whether it arrived.
---@async
---@param name string
---@param text string
---@return_overload "sent"
---@return_overload "refused" | "unknown", string
function M.send(name, text)
  local out, why, failure = agent({ "prompt", name, "--", text }, PROMPT_MS)
  if out then return "sent" end
  if failure == "never ran" or has_line_starting(why, NOTHING_TYPED) then return "refused", why end
  return "unknown", why
end

---@async
---@param name   string
---@param number integer
---@return_overload true
---@return_overload false, string
function M.choose(name, number)
  local out, why = agent({ "plugin", "choice", name, tostring(number) }, QUICK_MS)
  if not out then return false, why end
  return true
end

---@async
---@param name string
---@return_overload string[]
---@return_overload nil, string
function M.attach_cmd(name)
  local out, why = agent({ "plugin", "argv", name }, QUICK_MS)
  if not out then return nil, why end
  local argv = lines_of(out)
  if #argv == 0 then return nil, "agent plugin argv printed nothing" end
  return argv
end

---@async
---@param name string
---@return_overload string[]
---@return_overload nil, string
function M.scrollback(name)
  local out, why = agent({ "dump", name, "--scrollback", "--plain" }, DUMP_MS)
  if not out then return nil, why end
  return vim.split((out:gsub("%s+$", "")), "\n", { plain = true })
end

--- Prepares the agent (worktree, record, session layout) without starting
--- it, so the session runs in this nvim's own terminal. A new worktree is made
--- from the repo containing `cwd`.
---@async
---@param sub  "attach" | "checkout" | "repo"
---@param args string[]
---@param cwd  string
---@return_overload agent.Prepared
---@return_overload nil, string
function M.prepare(sub, args, cwd)
  local cmd = vim.list_extend({ sub }, args)
  table.insert(cmd, "--headless")
  local out, why = agent(cmd, PREPARE_MS, cwd)
  if not out then return nil, why end
  local prepared = parse_prepared(out)
  if not prepared then
    return nil, ("agent %s --headless printed no command:\n%s"):format(sub, out)
  end
  return prepared
end

--- Removes an agent's session, worktree and branches, or a repo session,
--- which is only a session.
---@async
---@param name    string
---@param consent agent.Consent
---@return agent.Removed | agent.RemovalRefused | agent.RemovalFailed
function M.remove(name, consent)
  local cmd = { "rm", name }
  if consent == "discard" then table.insert(cmd, "--force") end
  local out, said = agent(cmd, REMOVE_MS)
  if out then return { kind = "removed", summary = vim.trim(out), warnings = vim.trim(said) } end
  if has_line_starting(said, REFUSALS) then return { kind = "refused", why = said } end
  return { kind = "failed", why = said }
end

return M
