--- A fake `claude`, a Snacks stub and scratch files for the specs.
local decor = require("agent.generate.decor")

local M = {}

local CHUNK = 5

---@type string[] replies the next runs give, oldest first
local replies = {}
---@type string[] user messages sent to the fake, oldest first
M.sent = {}
---@type string[][] the command lines claude was started with, oldest first
M.argv = {}
---@type { level: string, msg: any }[]
M.notified = {}

local dir = vim.fn.tempname()
---@type table<string, any> globals a test may replace, put back after each
local saved = {}

---@param ev table
---@return string
local function event(ev)
  return vim.json.encode({ type = "stream_event", event = ev })
end

---@class tests.Tool
---@field name  string
---@field input table

---@param tools tests.Tool[]
---@return string[]
local function tool_lines(tools)
  local out = {}
  for i, tool in ipairs(tools) do
    vim.list_extend(out, {
      event({ type = "content_block_start", index = i, content_block = { type = "tool_use", name = tool.name } }),
      event({ type = "content_block_delta", index = i, delta = { type = "input_json_delta", partial_json = vim.json.encode(tool.input) } }),
      event({ type = "content_block_stop", index = i })
    })
  end
  return out
end

--- The reply as stream-json lines, its text cut into small deltas so
--- headers and notes arrive split. Tool calls come first.
---@param text  string
---@param tools tests.Tool[]
---@return string[] deltas, string result
local function stream_lines(text, tools)
  local out = { event({ type = "message_start" }) }
  vim.list_extend(out, tool_lines(tools))
  for i = 1, #text, CHUNK do
    table.insert(out, event({
      type = "content_block_delta",
      index = 0,
      delta = { type = "text_delta", text = text:sub(i, i + CHUNK - 1) }
    }))
  end
  return out, vim.json.encode({ type = "result", is_error = false, result = "" })
end

---@class tests.FakeProc
---@field state "running" | "paused" | "exited"

---@type tests.FakeProc?
local last
---@type fun()?
local resume_fn

---@class tests.Reply
---@field text   string
---@field pause? integer deltas sent before the reply waits for `resume`
---@field tools? tests.Tool[] calls made before the text

---@param opts    vim.SystemOpts
---@param on_exit fun(out: vim.SystemCompleted)
---@return tests.FakeProc
local function fake(opts, on_exit)
  local input = {}
  local proc = { state = "running" }
  local stdout = opts.stdout --[[@as fun(err: string?, data: string?)]]
  local function send(lines)
    for _, line in ipairs(lines) do stdout(nil, line .. "\n") end
  end
  local function finish(lines, result)
    send(lines)
    send({ result })
    stdout(nil, nil)
    on_exit({ code = 0, signal = 0, stdout = "", stderr = "" })
    proc.state = "exited"
  end
  function proc.write(_, data)
    if data then
      table.insert(input, data)
      return
    end
    table.insert(M.sent, vim.json.decode(table.concat(input)).message.content)
    local reply = assert(table.remove(replies, 1), "claude was asked with no reply queued") ---@type tests.Reply
    local lines, result = stream_lines(reply.text, reply.tools or {})
    if not reply.pause then return finish(lines, result) end
    local split = reply.pause + 1
    send(vim.list_slice(lines, 1, split))
    proc.state = "paused"
    resume_fn = function () finish(vim.list_slice(lines, split + 1), result) end
  end
  function proc.kill() end
  ---@param code integer
  ---@param err  string
  function proc.exit(code, err)
    opts.stderr(nil, err)
    stdout(nil, nil)
    on_exit({ code = code, signal = 0, stdout = "", stderr = err })
    proc.state = "exited"
  end
  last = proc
  return proc
end

function M.install()
  local real = vim.system
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.system = function (cmd, opts, on_exit)
    if cmd[1] == "claude" then
      table.insert(M.argv, cmd)
      return fake(opts, on_exit)
    end
    return real(cmd, opts, on_exit)
  end
  local function record(level)
    return function (msg) table.insert(M.notified, { level = level, msg = msg }) end
  end
  _G.Snacks = {
    notify = { info = record("info"), warn = record("warn"), error = record("error") },
    notifier = { notify = function () end }
  }
  vim.fn.mkdir(dir, "p")
  vim.fn.chdir(dir)
end

--- Sets `t[key]` to `value` until the test ends.
---@param t     table
---@param key   string
---@param value any
function M.replace(t, key, value)
  table.insert(saved, { t = t, key = key, value = rawget(t, key) })
  rawset(t, key, value)
end

---@param name  string
---@param lines string[]
---@return integer buf
function M.open(name, lines)
  local path = vim.fs.joinpath(dir, name)
  vim.fn.writefile(lines, path)
  vim.cmd.edit(vim.fn.fnameescape(path))
  return vim.api.nvim_get_current_buf()
end

---@param name  string
---@param lines string[]
function M.file(name, lines)
  vim.fn.writefile(lines, vim.fs.joinpath(dir, name))
end

---@param buf integer
---@return string[]
function M.lines(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

function M.flush()
  local flushed = false
  vim.schedule(function () vim.schedule(function () flushed = true end) end)
  assert(vim.wait(1000, function () return flushed end, 5), "the event loop never flushed")
end

--- Types `text` into the open box and sends it.
---@param text string
function M.answer(text)
  local box = assert(require("agent.generate.box").current(), "no prompt box is open")
  vim.api.nvim_buf_set_lines(box.buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
  box:submit()
end

--- Runs `agent.generate[fn]` up to its box, leaving the box open.
---@param fn "generate" | "follow_up"
function M.start(fn)
  require("agent.generate")[fn]()
end

--- Runs `agent.generate[fn]` with `answer` typed at the prompt (a fix has
--- none) and `reply` from Claude. Returns once the run has finished, or with
--- `pause`, once that many deltas of it are in.
---@param fn     "generate" | "follow_up" | "fix"
---@param answer string
---@param reply  string | tests.Reply
---@param pause? integer
function M.run(fn, answer, reply, pause)
  M.queue(reply, pause)
  require("agent.generate")[fn]()
  if fn ~= "fix" then M.answer(answer) end
  M.await()
end

--- Queues the reply the next run gives, for a run driven step by step:
--- `queue`, `start`, `answer`, then `await`.
---@param reply  string | tests.Reply
---@param pause? integer
function M.queue(reply, pause)
  table.insert(replies, type(reply) == "table" and reply or { text = reply, pause = pause })
  last = nil
end

--- Waits for the run asked last to finish, or with `pause`, to pause.
function M.await()
  local stopped = vim.wait(3000, function () return last ~= nil and last.state ~= "running" end, 5)
  assert(stopped, "claude never ran")
  M.flush()
end

--- Ends the last claude with `code`, printing `err`, before it was asked anything.
---@param code integer
---@param err  string
function M.exit(code, err)
  assert(last, "claude never started").exit(code, err)
  M.flush()
end

--- Sends the rest of a paused reply and waits for the run to finish.
function M.resume()
  local fn = assert(resume_fn, "no reply is paused")
  resume_fn = nil
  fn()
  M.flush()
end

--- Selects rows `first`..`last` linewise, leaving visual mode on.
---@param first integer 1-based
---@param last  integer
function M.select(first, last)
  M.cursor(first)
  vim.api.nvim_feedkeys("V" .. (last > first and ((last - first) .. "j") or ""), "xn!", false)
end

---@param row integer 1-based
---@param col? integer 0-based
function M.cursor(row, col)
  vim.api.nvim_win_set_cursor(0, { row, col or 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = vim.api.nvim_get_current_buf() })
end

---@param buf integer
---@return vim.api.keyset.get_extmark_item[]
function M.decor(buf)
  return vim.api.nvim_buf_get_extmarks(buf, decor.DECOR, 0, -1, { details = true })
end

---@param buf integer
---@return vim.api.keyset.get_extmark_item[]
function M.marks(buf)
  return vim.api.nvim_buf_get_extmarks(buf, decor.HUNKS, 0, -1, { details = true })
end

---@param chunks table[]
---@return string
local function joined(chunks)
  return table.concat(vim.tbl_map(function (c) return c[1] end, chunks))
end

---@param buf integer
---@return string[]
function M.virt_lines(buf)
  local out = {}
  for _, m in ipairs(M.marks(buf)) do
    for _, line in ipairs(m[4].virt_lines or {}) do table.insert(out, joined(line)) end
  end
  return out
end

---@param buf integer
---@return string[]
function M.labels(buf)
  local out = {}
  for _, m in ipairs(M.decor(buf)) do
    if m[4].virt_text then table.insert(out, joined(m[4].virt_text)) end
  end
  return out
end

function M.reset()
  if resume_fn then pcall(M.resume) end
  local box = require("agent.generate.box").current()
  if box then box:cancel() end
  vim.cmd.stopinsert()
  replies = {}
  M.sent = {}
  M.argv = {}
  M.notified = {}
  for i = #saved, 1, -1 do rawset(saved[i].t, saved[i].key, saved[i].value) end
  saved = {}
  vim.cmd("silent! only")
  vim.cmd("silent! %bwipeout!")
  M.flush()
end

return M
