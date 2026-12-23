--- A fake `claude`, a Snacks stub and scratch files for the specs.
local decor = require("agent.generate.decor")

local M = {}

local CHUNK = 5

---@type tests.Reply[] replies the next runs give, oldest first
local replies = {}
---@type string[] user messages sent to the fake, oldest first
M.sent = {}
---@type string[][] the command lines claude was started with, oldest first
M.argv = {}
---@type { level: string, msg: any }[]
M.notified = {}

local dir = vim.fn.tempname()
---@class tests.Saved
---@field t     table
---@field key   string
---@field value any

---@type tests.Saved[] what tests replaced, put back after each
local saved = {}

--- Fails the test with `what` when `value` is missing.
---@generic T
---@param value T?
---@param what  string
---@return std.NotNull<T>
function M.must(value, what)
  if value == nil then error(what, 2) end
  return value
end

---@param level string
---@return fun(msg: any)
local function record(level)
  return function (msg) table.insert(M.notified, { level = level, msg = msg }) end
end

_G.Snacks = {
  notify = { info = record("info"), warn = record("warn"), error = record("error") },
  notifier = { notify = function () end }
}

---@param ev table
---@return string
local function event(ev)
  return vim.json.encode({ type = "stream_event", event = ev })
end

---@class tests.Tool
---@field name  string
---@field input table

---@param tool tests.Tool
---@return string[]
local function tool_lines(tool)
  return {
    event({ type = "content_block_start", index = 1, content_block = { type = "tool_use", name = tool.name } }),
    event({ type = "content_block_delta", index = 1, delta = { type = "input_json_delta", partial_json = vim.json.encode(tool.input) } }),
    event({ type = "content_block_stop", index = 1 })
  }
end

--- A message ending some other way than the reply's parts imply. A dropped
--- connection gives no `stop_reason`, and may leave a tool call `unfinished`.
---@class tests.MessageEnd
---@field stop_reason? string
---@field unfinished?  string the tool's name

---@param ending tests.MessageEnd
---@return string[]
local function end_lines(ending)
  local out = {}
  if ending.unfinished then
    local call = { type = "tool_use", name = ending.unfinished }
    table.insert(out, event({ type = "content_block_start", index = 0, content_block = call }))
  end
  if ending.stop_reason then
    table.insert(out, event({ type = "message_delta", delta = { stop_reason = ending.stop_reason } }))
  end
  table.insert(out, event({ type = "message_stop" }))
  return out
end

--- Cut into small deltas so headers and notes arrive split.
---@param text string
---@return string[]
local function text_lines(text)
  local out = {}
  for i = 1, #text, CHUNK do
    table.insert(out, event({
      type = "content_block_delta",
      index = 0,
      delta = { type = "text_delta", text = text:sub(i, i + CHUNK - 1) }
    }))
  end
  table.insert(out, event({ type = "content_block_stop", index = 0 }))
  return out
end

--- The reply as stream-json lines, each message with the stop reason claude
--- would give it. Text after a tool call or a message's end is a new message.
---@param parts (string | tests.Tool | tests.MessageEnd)[]
---@return string[]
local function stream_lines(parts)
  local out = {}
  ---@type "ended" | "text" | "called"
  local message = "ended"
  local function start()
    if message == "ended" then table.insert(out, event({ type = "message_start" })) end
  end
  ---@param ending tests.MessageEnd
  local function stop(ending)
    vim.list_extend(out, end_lines(ending))
    message = "ended"
  end
  local function complete()
    if message ~= "ended" then stop({ stop_reason = message == "called" and "tool_use" or "end_turn" }) end
  end
  for _, part in ipairs(parts) do
    if type(part) == "string" then
      if message == "called" then complete() end
      start()
      vim.list_extend(out, text_lines(part))
      message = "text"
    elseif part.name then
      start()
      vim.list_extend(out, tool_lines(part))
      message = "called"
    else
      stop(part)
    end
  end
  complete()
  return out
end

local SUCCESS = { type = "result", subtype = "success", is_error = false, result = "", stop_reason = "end_turn" }

---@class tests.FakeProc
---@field state  "running" | "paused" | "exited"
---@field killed boolean
---@field write  fun(self: tests.FakeProc, data: string?)
---@field kill   fun()
---@field exit   fun(code: integer, err: string)

---@type tests.FakeProc?
local asked
---@type fun()?
local resume_fn

---@class tests.Reply
---@field text   string
---@field pause? integer deltas sent before the reply waits for `resume`
---@field tools? tests.Tool[] calls made before the text
---@field after? (string | tests.Tool | tests.MessageEnd)[] calls and text that follow it
---@field result? table | false the result message instead of a successful one, false for none

---@param opts    vim.SystemOpts
---@param on_exit fun(out: vim.SystemCompleted)
---@return tests.FakeProc
local function fake(opts, on_exit)
  local input = {}
  local proc = { state = "running", killed = false }
  local stdout, stderr = opts.stdout, opts.stderr
  assert(type(stdout) == "function", "claude was started without a stdout reader")
  assert(type(stderr) == "function", "claude was started without a stderr reader")
  ---@param lines string[]
  local function send(lines)
    for _, line in ipairs(lines) do stdout(nil, line .. "\n") end
  end
  ---@param lines   string[]
  ---@param result? string
  local function finish(lines, result)
    send(lines)
    send({ result })
    stdout(nil, nil)
    on_exit({ code = 0, signal = 0, stdout = "", stderr = "" })
    proc.state = "exited"
  end
  ---@param data string? nil closes stdin
  function proc.write(_, data)
    if data then
      table.insert(input, data)
      return
    end
    table.insert(M.sent, vim.json.decode(table.concat(input)).message.content)
    local reply = M.must(table.remove(replies, 1), "claude was asked with no reply queued")
    local parts = {}
    vim.list_extend(parts, reply.tools or {})
    table.insert(parts, reply.text)
    vim.list_extend(parts, reply.after or {})
    local lines = stream_lines(parts)
    local result = reply.result ~= false and vim.json.encode(reply.result or SUCCESS) or nil
    if not reply.pause then
      finish(lines, result)
      return
    end
    local split = reply.pause + 1
    send(vim.list_slice(lines, 1, split))
    proc.state = "paused"
    resume_fn = function () finish(vim.list_slice(lines, split + 1), result) end
  end
  function proc.kill() proc.killed = true end
  ---@param code integer
  ---@param err  string
  function proc.exit(code, err)
    stderr(nil, err)
    stdout(nil, nil)
    on_exit({ code = code, signal = 0, stdout = "", stderr = err })
    proc.state = "exited"
  end
  asked = proc
  return proc
end

function M.install()
  local real = vim.system
  ---@param cmd      string[]
  ---@param opts?    vim.SystemOpts
  ---@param on_exit? fun(out: vim.SystemCompleted)
  ---@return vim.SystemObj | tests.FakeProc
  vim.system = function (cmd, opts, on_exit)
    if cmd[1] == "claude" then
      table.insert(M.argv, cmd)
      assert(opts and on_exit, "claude was started without options or an exit handler")
      return fake(opts, on_exit)
    end
    return real(cmd, opts, on_exit)
  end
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
  asked = nil
end

--- Waits for the run asked last to finish, or with `pause`, to pause.
function M.await()
  local stopped = vim.wait(3000, function () return asked ~= nil and asked.state ~= "running" end, 5)
  assert(stopped, "claude never ran")
  M.flush()
end

--- Ends the last claude with `code`, printing `err`, before it was asked anything.
---@param code integer
---@param err  string
function M.exit(code, err)
  assert(asked, "claude never started").exit(code, err)
  M.flush()
end

---@return boolean whether the last claude was told to stop
function M.killed()
  return assert(asked, "claude never started").killed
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

---@class tests.Extmark
---@field [1] integer id
---@field [2] integer row
---@field [3] integer col
---@field [4] vim.api.keyset.extmark_details

---@param buf integer
---@param ns  integer
---@return tests.Extmark[]
function M.extmarks(buf, ns)
  return vim.tbl_map(function (m)
    return { m[1], m[2], m[3], M.must(m[4], "extmark without details") }
  end, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true }))
end

---@param buf integer
---@return tests.Extmark[]
function M.decor(buf)
  return M.extmarks(buf, decor.DECOR)
end

---@param buf integer
---@return tests.Extmark[]
function M.marks(buf)
  return M.extmarks(buf, decor.HUNKS)
end

--- The chunks of the first virtual line of the buffer's first hunk mark.
---@param buf integer
---@return [string, string][]
function M.first_virt_line(buf)
  local mark = M.must(M.marks(buf)[1], "no hunk mark")
  local lines = M.must(mark[4].virt_lines, "the hunk mark has no virtual lines")
  return M.must(lines[1], "the hunk mark has no virtual lines")
end

---@param lines string[]
---@param value string
---@return integer 1-based
function M.index_of(lines, value)
  for i, line in ipairs(lines) do
    if line == value then return i end
  end
  error(("no %q in %s"):format(value, vim.inspect(lines)), 2)
end

---@return string the system prompt of the last claude started
function M.system_prompt()
  local argv = M.must(M.argv[#M.argv], "claude never started")
  return M.must(argv[M.index_of(argv, "--system-prompt") + 1], "claude was given no system prompt")
end

---@param i integer
---@return any msg of the `i`th notification
function M.message(i)
  return M.must(M.notified[i], "no notification " .. i).msg
end

---@class tests.PickerOpts
---@field finder  fun(): snacks.picker.finder.Item[]
---@field format  fun(item: snacks.picker.finder.Item): snacks.picker.Highlight[]
---@field actions table<string, fun(picker: table)>

---@return tests.PickerOpts opts the hunk picker was opened with
function M.open_picker()
  ---@type tests.PickerOpts?
  local opts
  M.replace(Snacks, "picker", { pick = function (o) opts = o end })
  require("agent.generate.picker").open()
  return M.must(opts, "the picker never opened")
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
