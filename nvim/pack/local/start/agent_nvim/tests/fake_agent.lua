--- A fake `agent` command, answering each command line it was told about.
local h = require("helpers")

local M = {}

---@class tests.agent.Answer
---@field out?   string
---@field err?   string
---@field code?  integer
---@field hangs? boolean Never answers, so the caller's timeout ends it

---@class tests.agent.Call
---@field line string  The arguments joined with spaces
---@field cwd? string

---@class tests.Agent
---@field calls   tests.agent.Call[] Oldest first
---@field answers table<string, tests.agent.Answer> By the arguments joined with spaces

local HANG_MS = 30

--- Puts the fake in place until the test ends. A command line without an
--- answer fails the way an unknown one does.
---@param answers table<string, tests.agent.Answer>
---@return tests.Agent
function M.install(answers)
  ---@type tests.Agent
  local agent = { calls = {}, answers = answers }
  local real = vim.system
  ---@param cmd      string[]
  ---@param opts?    vim.SystemOpts
  ---@param on_exit? fun(out: vim.SystemCompleted)
  ---@return vim.SystemObj?
  h.replace(vim, "system", function (cmd, opts, on_exit)
    if cmd[1] ~= "agent" then return real(cmd, opts, on_exit) end
    assert(opts and on_exit, "agent was started without options or an exit handler")
    local line = table.concat(cmd, " ", 2)
    table.insert(agent.calls, { line = line, cwd = opts.cwd })
    local answer = agent.answers[line] or { code = 2, err = "no answer for: " .. line }
    if answer.hangs then return real({ "sleep", "5" }, { text = true, timeout = HANG_MS }, on_exit) end
    vim.schedule(function ()
      on_exit({ code = answer.code or 0, signal = 0, stdout = answer.out or "", stderr = answer.err or "" })
    end)
  end)
  return agent
end

---@param agent tests.Agent
---@return string[]
function M.lines(agent)
  return vim.tbl_map(function (call) return call.line end, agent.calls)
end

return M
