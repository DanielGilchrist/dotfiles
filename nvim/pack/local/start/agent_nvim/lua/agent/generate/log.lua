local notify = require("utils.notify").with_title("agent")

--- The last run's raw reply per origin buffer, for working out afterwards
--- why a block landed where it did, or didn't.
---@class AgentGenerateLog
local M = {}

local NONE = "no generation has run yet"
local MAX_HEIGHT = 0.4
local GLYPH = { ok = "✓", failed = "✗" }

---@alias agent.gen.LogEntry
---| { kind: "text", text: string }
---| { kind: "tool", label: string }

--- What a run streamed, in order, while it runs.
---@class agent.gen.Transcript
---@field file    string the origin buffer's name
---@field entries agent.gen.LogEntry[]

---@class agent.gen.RunLog
---@field transcript agent.gen.Transcript
---@field sent       agent.gen.Sent
---@field steps      agent.gen.Step[]
---@field result     agent.gen.Result
---@field order      integer runs logged before it, anywhere

---@type table<integer, agent.gen.RunLog>
local logs = {}
local logged = 0

---@param file string
---@return agent.gen.Transcript
function M.transcript(file)
  return { file = file, entries = {} }
end

---@param t     agent.gen.Transcript
---@param delta string
function M.text(t, delta)
  local last = t.entries[#t.entries]
  if last and last.kind == "text" then
    last.text = last.text .. delta
    return
  end
  table.insert(t.entries, { kind = "text", text = delta })
end

---@param t     agent.gen.Transcript
---@param label string
function M.tool(t, label)
  table.insert(t.entries, { kind = "tool", label = label })
end

---@param buf integer
---@param log { transcript: agent.gen.Transcript, sent: agent.gen.Sent, steps: agent.gen.Step[], result: agent.gen.Result }
function M.record(buf, log)
  logged = logged + 1
  logs[buf] = vim.tbl_extend("error", log, { order = logged })
end

---@return agent.gen.RunLog?
local function latest()
  local best
  for _, log in pairs(logs) do
    if not best or log.order > best.order then best = log end
  end
  return best
end

---@param text string
---@return string a fence longer than any run of backticks in it
local function fence(text)
  local longest = 2
  for run in text:gmatch("`+") do longest = math.max(longest, #run) end
  return ("`"):rep(longest + 1)
end

---@param entries agent.gen.LogEntry[]
---@return string
local function reply_text(entries)
  local out = ""
  for _, e in ipairs(entries) do
    if e.kind == "text" then
      out = out .. e.text
    else
      if out ~= "" and out:sub(-1) ~= "\n" then out = out .. "\n" end
      out = out .. "» " .. e.label .. "\n"
    end
  end
  return out
end

---@param result agent.gen.Result
---@return string
local function result_line(result)
  if result.kind == "failed" then return "failed: " .. result.err end
  return result.kind
end

---@param log agent.gen.RunLog
---@return string[]
local function render(log)
  local lines = {
    ("# claude · %s · %s"):format(log.transcript.file, result_line(log.result)),
    "",
    "## Ask",
    ""
  }
  local ask = log.sent.kind == "sent" and log.sent.ask or "(not sent)"
  for _, l in ipairs(vim.split(ask, "\n", { plain = true })) do table.insert(lines, "> " .. l) end
  vim.list_extend(lines, { "", "## Steps", "" })
  for _, s in ipairs(log.steps) do table.insert(lines, ("- %s %s"):format(GLYPH[s.kind], s.label)) end
  if #log.steps == 0 then table.insert(lines, "(none)") end
  vim.list_extend(lines, { "", "## Reply", "" })
  local text = reply_text(log.transcript.entries)
  local f = fence(text)
  table.insert(lines, f)
  vim.list_extend(lines, vim.split(text:gsub("\n$", ""), "\n", { plain = true }))
  table.insert(lines, f)
  return lines
end

---@param lines string[]
---@param file  string
local function show(lines, file)
  local name = "agent-generate-log://" .. file
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == name then pcall(vim.api.nvim_buf_delete, b, { force = true }) end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_name(buf, name)
  local height = math.max(5, math.min(#lines, math.floor(vim.o.lines * MAX_HEIGHT)))
  vim.api.nvim_open_win(buf, true, { split = "below", win = -1, height = height })
  vim.keymap.set("n", "q", "<Cmd>close<CR>", { buffer = buf, desc = "agent: close the log" })
end

--- The current buffer's last run, or the latest anywhere when it has none.
---@param buf integer
function M.open(buf)
  local log = logs[buf] or latest()
  if not log then
    notify.info(NONE)
    return
  end
  show(render(log), log.transcript.file)
end

return M
