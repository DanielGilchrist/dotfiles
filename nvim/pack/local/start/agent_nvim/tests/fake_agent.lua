--- A fake `agent` command, answering each command line it was told about.
local h = require("helpers")

local M = {}

---@class tests.agent.Answer
---@field out?   string
---@field err?   string
---@field code?  integer
---@field hangs? boolean Never answers, so the caller's timeout ends it
---@field runs?  fun() What the command does before it answers
---@field after? fun(): boolean Answers only once this is true

---@class tests.agent.Call
---@field line string  The arguments joined with spaces
---@field cwd? string

---@class tests.Agent
---@field calls   tests.agent.Call[] Oldest first
---@field answers table<string, tests.agent.Answer> By the arguments joined with spaces, or by how they start and a `*`

local HANG_MS = 30

--- What `agent prompt` ends with when it typed nothing into fix.
---@type tests.agent.Answer
M.REFUSED = { code = 1, err = "Error: nothing sent: fix is asking \u{b7} attach to answer\n" }

--- What it ends with when it typed into fix and heard nothing back.
---@type tests.agent.Answer
M.SILENT = {
  code = 1,
  err = "Error: typing into fix: the host didn't answer within 5s\n\nCaused by:\n    the host didn't answer within 5s\n"
}

---@param answers table<string, tests.agent.Answer>
---@param line    string
---@return tests.agent.Answer?
local function answer_to(answers, line)
  for key, answer in pairs(answers) do
    if key == line or vim.endswith(key, "*") and vim.startswith(line, key:sub(1, -2)) then return answer end
  end
end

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
    local answer = answer_to(agent.answers, line) or { code = 2, err = "no answer for: " .. line }
    if answer.hangs then return real({ "sleep", "5" }, { text = true, timeout = HANG_MS }, on_exit) end
    if answer.runs then answer.runs() end
    local function reply()
      if answer.after and not answer.after() then
        vim.defer_fn(reply, 5)
        return
      end
      on_exit({ code = answer.code or 0, signal = 0, stdout = answer.out or "", stderr = answer.err or "" })
    end
    vim.schedule(reply)
  end)
  return agent
end

---@param agent tests.Agent
---@return string[]
function M.lines(agent)
  return vim.tbl_map(function (call) return call.line end, agent.calls)
end

return M
