local ask_box = require("agent.generate.box")
local config = require("agent.config")
local history = require("agent.generate.history")
local hover = require("agent.generate.hover")
local hunks = require("agent.generate.hunks")
local log = require("agent.generate.log")
local place = require("agent.generate.place")
local prompt = require("agent.generate.prompt")
local stream = require("agent.generate.stream")
local target = require("agent.generate.target")
local util = require("agent.generate.util")
local view = require("agent.generate.view")
require("agent.generate.highlights")
local notify = require("utils.notify").with_title("agent")

---@class AgentGenerate
local M = {}

local HOVER_WAIT_MS = 600
local STOP_KEYS = { "<Esc>", "<C-c>" }
local STOP_TYPED = {}
for _, lhs in ipairs(STOP_KEYS) do STOP_TYPED[vim.keycode(lhs)] = true end
---@type agent.gen.Looking
local THINKING = { kind = "looking", label = "thinking" }
local NO_HISTORY = "no earlier generation in this buffer"
local STARTED_AGAIN = "claude broke off its reply and started again"
local CUT_OFF = "the reply was cut off before its end"
local SPAN_GONE = "the last generation's code is gone (deleted)"

---@class agent.gen.AskRequest
---@field kind "ask"

--- `diagnostics` start on `row`, the cursor row at the keypress. `context`
--- start above it and cover it. One of the two has some.
---@class agent.gen.FixRequest
---@field kind        "fix"
---@field row         integer
---@field diagnostics vim.Diagnostic[]
---@field context     vim.Diagnostic[]

--- What a follow-up reworks: the cursor or selection, lines, or the point a
--- pending deletion took its lines from, before row `before`.
---@alias agent.gen.FollowTarget agent.gen.HereFollow | agent.gen.LinesFollow | agent.gen.GapFollow

---@class agent.gen.HereFollow
---@field kind "here"

---@class agent.gen.LinesFollow
---@field kind  "lines"
---@field first integer
---@field last  integer

---@class agent.gen.GapFollow
---@field kind   "gap"
---@field before integer

---@class agent.gen.FollowUpRequest
---@field kind  "follow_up"
---@field turns agent.gen.Turn[]
---@field at    agent.gen.FollowTarget

---@alias agent.gen.Request agent.gen.AskRequest | agent.gen.FixRequest | agent.gen.FollowUpRequest

---@class agent.gen.TypedAsk
---@field kind "typed"
---@field text string

---@class agent.gen.FixAsk
---@field kind "fix"
---@field fix  agent.gen.FixRequest

---@alias agent.gen.Ask agent.gen.TypedAsk | agent.gen.FixAsk

---@class agent.gen.Looking
---@field kind  "looking"
---@field label string

---@class agent.gen.Writing
---@field kind   "writing"
---@field region agent.gen.Region

---@class agent.gen.Running
---@field kind       "running"
---@field ask?       string what the message asked for, nil while the hovers come in before it is sent
---@field parser     agent.gen.Parser
---@field message    "open" | "whole" the last message, "open" until its stop reason
---@field view       agent.gen.View
---@field saved_maps table<string, table>
---@field tools      table<number, { name: string, json: string }?> tool calls being streamed, by content index
---@field now        agent.gen.Looking | agent.gen.Writing
---@field typed      boolean whether the user pressed a key since it started
---@field pending?   integer extmark highlighting the lines a rewrite replaces, until its first block lands
---@field transcript agent.gen.Transcript

--- Until the box opens, and for a fix, which has nothing to ask.
---@class agent.gen.Starting
---@field kind "starting"

---@class agent.gen.Asking
---@field kind "asking"
---@field box  agent.gen.Box

---@class agent.gen.Done
---@field kind "done"

---@class agent.gen.Job : agent.gen.Placing
---@field win     integer
---@field request agent.gen.AskRequest | agent.gen.FixRequest | agent.gen.FollowUpRequest
---@field phase   agent.gen.Starting | agent.gen.Asking | agent.gen.Running | agent.gen.Done
---@field proc    vim.SystemObj
---@field autocmd integer

---@type table<integer, agent.gen.Job?>
local jobs = {}
local job_count = 0

---@param job agent.gen.Job
---@return string
local function here_label(job)
  return target.here_label(job.target)
end

--- The pending hunks in each loaded buffer the run wrote to, including
--- those of earlier runs.
---@param job   agent.gen.Job
---@param skip? integer a buffer that may be closing
---@return table<integer, agent.gen.Placed[]>
local function pending_by_buf(job, skip)
  local out = {}
  for _, r in ipairs(job.regions) do
    if r.buf ~= skip and not out[r.buf] and vim.api.nvim_buf_is_loaded(r.buf) then out[r.buf] = hunks.pending(r.buf) end
  end
  return out
end

---@param job     agent.gen.Job
---@param pending table<integer, agent.gen.Placed[]>
---@return vim.quickfix.entry[]
local function quickfix_items(job, pending)
  local items = {}
  for _, r in ipairs(job.regions) do
    local row = util.text_pos_opt(r.buf, job.ns, r.start)
    if row then
      local text = "claude: " .. stream.describe(r.dest, here_label(job))
      if r.note then text = text .. " · " .. util.notes({ r.note }) end
      if hunks.covers(pending[r.buf] or {}, row) then text = text .. " · pending" end
      table.insert(items, { bufnr = r.buf, lnum = row + 1, col = 1, text = text })
    end
  end
  return items
end

---@param job agent.gen.Job
---@return { start: integer, stop: integer }?
local function primary_span(job)
  local here = place.here_regions(job)
  if #here > 0 then return { start = here[1].start, stop = here[#here].stop } end
  for _, r in ipairs(job.regions) do
    if r.buf == job.buf then return { start = r.start, stop = r.stop } end
  end
end

---@param buf integer
---@param row integer
---@param col integer
---@return integer row, integer col
local function char_before(buf, row, col)
  if col == 0 then return row - 1, math.max(0, #util.line(buf, row - 1) - 1) end
  return row, col - 1 + vim.str_utf_start(util.line(buf, row), col)
end

---@param buf  integer
---@param name string
---@param row  integer 0-based
---@param col  integer
local function set_mark(buf, name, row, col)
  vim.api.nvim_buf_set_mark(buf, name, row + 1, col, {})
end

---@param job agent.gen.Job
---@return agent.gen.Span?
local function landed_span(job)
  local span = primary_span(job)
  if not span then return nil end
  local sr, sc = util.pos(job.buf, job.ns, span.start)
  local er, ec = util.pos(job.buf, job.ns, span.stop)
  if sr == er and sc == ec then return nil end
  return { start_row = sr, start_col = sc, end_row = er, end_col = ec }
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
local function land(job, running)
  if not vim.api.nvim_win_is_valid(job.win) or vim.api.nvim_win_get_buf(job.win) ~= job.buf then return end
  local span = landed_span(job)
  if not span then return end
  local sr, sc = span.start_row, span.start_col
  local lr, lc = char_before(job.buf, span.end_row, span.end_col)
  if not running.typed then
    vim.api.nvim_win_call(job.win, function () vim.cmd("normal! v\27") end)
    vim.api.nvim_win_set_cursor(job.win, { lr + 1, lc })
    set_mark(job.buf, "<", sr, sc)
    set_mark(job.buf, ">", lr, lc)
  end
  set_mark(job.buf, "[", sr, sc)
  set_mark(job.buf, "]", lr, lc)
end

---@param job agent.gen.Job
local function clear_marks(job)
  place.release(job)
  for buf in pairs(vim.tbl_extend("force", { [job.buf] = true }, job.bufs)) do
    if vim.api.nvim_buf_is_loaded(buf) then vim.api.nvim_buf_clear_namespace(buf, job.ns, 0, -1) end
  end
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
---@param pending table<integer, agent.gen.Placed[]>
local function settle(job, running, pending)
  if vim.api.nvim_buf_is_loaded(job.buf) then pcall(land, job, running) end
  local items = quickfix_items(job, pending)
  if #items > 0 then vim.fn.setqflist({}, " ", { title = "claude generate", items = items }) end
end

---@param job agent.gen.Job
---@return string
local function reply_text(job)
  local blocks = {}
  for _, r in ipairs(job.regions) do
    table.insert(blocks, stream.format(r.dest, here_label(job), r.note) .. "\n" .. r.text)
  end
  return table.concat(blocks, "\n")
end

--- Only finished or stopped runs that wrote something are remembered. A
--- cancelled one may be the buffer closing, and must not outlive it.
---@param job     agent.gen.Job
---@param running agent.gen.Running
---@param result  agent.gen.Result
local function record(job, running, result)
  if not (result.kind == "ok" or result.kind == "stopped") then return end
  if not running.ask or #job.regions == 0 then return end
  history.record(job.buf, { ask = running.ask, reply = reply_text(job) }, landed_span(job))
end

---@param result agent.gen.Finished | agent.gen.Stopped | agent.gen.Cancelled | agent.gen.Failed
---@return string
local function stop_reason(result)
  if result.kind == "failed" then return result.err end
  if result.kind == "cancelled" then return "the buffer closed" end
  return "claude exited"
end

--- A buffer closed under an empty box needs no word, anything else does.
---@param box    agent.gen.Box
---@param result agent.gen.Result
local function abandon_ask(box, result)
  local text = box:abandon()
  if result.kind == "cancelled" and not text then return end
  local msg = "claude stopped before the prompt was sent: " .. stop_reason(result)
  if text then msg = msg .. ". ↑ in the next prompt brings back what you typed" end
  notify.error(msg)
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
local function release_keys(job, running)
  vim.on_key(nil, job.ns)
  if vim.api.nvim_buf_is_loaded(job.buf) then pcall(util.restore_keys, job.buf, running.saved_maps) end
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
---@param result  agent.gen.Result
local function wrap_up(job, running, result)
  place.look(job)
  running.view:close(result)
  log.record(job.buf, { transcript = running.transcript, ask = running.ask, steps = running.view.steps, result = result })
  settle(job, running, pending_by_buf(job, result.kind == "cancelled" and job.buf or nil))
  record(job, running, result)
end

---@param job    agent.gen.Job
---@param result agent.gen.Finished | agent.gen.Stopped | agent.gen.Cancelled | agent.gen.Failed
local function finish(job, result)
  local prev = job.phase
  if prev.kind == "done" then return end
  job.phase = { kind = "done" }
  if jobs[job.buf] == job then jobs[job.buf] = nil end
  pcall(job.proc.kill, job.proc, 15)
  pcall(vim.api.nvim_del_autocmd, job.autocmd)
  if prev.kind == "asking" then
    clear_marks(job)
    abandon_ask(prev.box, result)
    return
  end
  if prev.kind ~= "running" then
    clear_marks(job)
    if result.kind == "failed" then notify.error(result.err) end
    return
  end
  release_keys(job, prev)
  prev.parser.abandon()
  local ok, err = pcall(wrap_up, job, prev, result)
  clear_marks(job)
  if not ok then notify.error("couldn't finish the generation: " .. tostring(err)) end
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
local function clear_pending(job, running)
  if running.pending then pcall(vim.api.nvim_buf_del_extmark, job.buf, job.ns, running.pending) end
  running.pending = nil
end

---@param job    agent.gen.Job
---@param dest   agent.gen.Dest
---@param landed agent.gen.Dest
---@return string
local function landed_label(job, dest, landed)
  local here = here_label(job)
  if dest.kind == landed.kind then return stream.describe(landed, here) end
  return ("%s → %s"):format(stream.describe(dest, here), stream.describe(landed, here))
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
---@param dest    agent.gen.Dest
---@param note?   string
---@return agent.gen.OpenBlock?
local function open_block(job, running, dest, note)
  local region, hunk, err = place.open_block(job, dest, note)
  if not (region and hunk) then
    running.view:push("failed", stream.describe(dest, here_label(job)) .. ": " .. tostring(err))
    return nil
  end
  if region.dest.kind == "here" then clear_pending(job, running) end
  running.now = { kind = "writing", region = region }
  running.view:push("ok", landed_label(job, dest, region.dest))
  ---@type agent.gen.OpenBlock
  local block = {
    landed = region.dest,
    write = function (text)
      local row = place.insert(job, region, hunk, text)
      if row then
        running.view:track(region.buf, row)
      else
        running.view:push("failed", landed_label(job, dest, region.dest) .. ": where it was being written is gone, so the rest was left out")
      end
      return row ~= nil
    end,
    close = function ()
      running.now = THINKING
      local ok, close_err = pcall(place.close, job, region, hunk)
      if not ok then notify.error("couldn't finish the last block: " .. tostring(close_err)) end
    end
  }
  local shown, show_err = pcall(running.view.track, running.view, region.buf, (util.pos(region.buf, job.ns, region.start)))
  if not shown then
    block.close()
    error(show_err, 0)
  end
  return block
end

---@param json string
---@return table
local function tool_input(json)
  local ok, input = pcall(vim.json.decode, json)
  return ok and type(input) == "table" and input or {}
end

---@param name  string
---@param input table
---@return string
local function tool_label(name, input)
  local path, pattern = input.file_path, input.pattern
  if name == "Read" and type(path) == "string" then return "read " .. vim.fn.fnamemodify(path, ":~:.") end
  if name == "Grep" and type(pattern) == "string" then return ("grep %q"):format(pattern) end
  if name == "Glob" and type(pattern) == "string" then return "glob " .. pattern end
  return name:lower()
end

--- A tool call interrupts the reply once it is whole: one cut short by a
--- dropped connection never ran, and its message starts again.
---@param job     agent.gen.Job
---@param running agent.gen.Running
---@param ev      agent.gen.MessageEvent | agent.gen.TextEvent | agent.gen.ToolEvent | agent.gen.ToolInputEvent | agent.gen.BlockStopEvent | agent.gen.WholeEvent
local function on_stream_event(job, running, ev)
  if ev.kind == "message" then
    local whole = running.message == "whole"
    running.message = "open"
    running.tools = {}
    if whole then
      running.parser.interrupt()
    elseif not running.parser.new_message() then
      finish(job, { kind = "failed", err = STARTED_AGAIN })
    end
  elseif ev.kind == "whole" then
    running.message = "whole"
  elseif ev.kind == "text" then
    log.text(running.transcript, ev.text)
    running.parser.feed(ev.text)
  elseif ev.kind == "tool" then
    running.tools[ev.index] = { name = ev.name, json = "" }
    running.now = { kind = "looking", label = "looking" }
  elseif ev.kind == "tool_input" then
    local tool = running.tools[ev.index]
    if tool then tool.json = tool.json .. ev.json end
  else
    local tool = running.tools[ev.index]
    if not tool then return end
    running.tools[ev.index] = nil
    running.parser.interrupt()
    local input = tool_input(tool.json)
    if tool.name == "Read" and type(input.file_path) == "string" then place.reads(job, input.file_path) end
    local label = tool_label(tool.name, input)
    running.now = { kind = "looking", label = label }
    log.tool(running.transcript, label)
    running.view:push("ok", label)
  end
end

--- Claude says it succeeded, by its result or its exit code.
---@param job agent.gen.Job
local function succeed(job)
  local phase = job.phase
  if phase.kind == "running" then
    if phase.message == "open" then
      finish(job, { kind = "failed", err = CUT_OFF })
      return
    end
    phase.parser.finish(true)
  end
  finish(job, { kind = "ok" })
end

---@param job  agent.gen.Job
---@param line string
local function on_line(job, line)
  local ev = stream.event(line)
  if not ev then return end
  local phase = job.phase
  if ev.kind == "result" then
    if ev.result.kind == "ok" then
      succeed(job)
    else
      finish(job, ev.result)
    end
  elseif phase.kind == "running" then
    on_stream_event(job, phase, ev)
  end
end

---@param job   agent.gen.Job
---@param lines string[]
local function on_lines(job, lines)
  for _, l in ipairs(lines) do
    if job.phase.kind == "done" then return end
    local ok, err = pcall(on_line, job, l)
    if not ok then finish(job, { kind = "failed", err = tostring(err) }) end
  end
end

---@param job  agent.gen.Job
---@param code integer
---@param msg  string
local function on_exit(job, code, msg)
  if code ~= 0 then
    finish(job, { kind = "failed", err = ("claude exited %d%s"):format(code, msg ~= "" and (": " .. msg) or "") })
    return
  end
  local ok, err = pcall(succeed, job)
  if not ok then finish(job, { kind = "failed", err = tostring(err) }) end
end

---@param request agent.gen.Request
---@param at      agent.gen.Target
---@return agent.gen.Focus
local function focus(request, at)
  if request.kind == "fix" then return "fix" end
  return at.kind == "replace" and "rewrite" or "cursor"
end

---@param cwd     string
---@param command string[]
---@param printed fun(lines: string[])
---@param exited  fun(code: integer, msg: string)
---@return vim.SystemObj? proc nil when claude can't be started, which is reported
local function spawn(cwd, command, printed, exited)
  local partial = ""
  local stderr = {}
  local ok, proc = pcall(vim.system, command, {
    stdin = true,
    text = true,
    cwd = cwd,
    stdout = function (_, data)
      local lines
      if data then
        lines = vim.split(partial .. data, "\n", { plain = true })
        partial = table.remove(lines)
      else
        lines = { partial }
        partial = ""
      end
      vim.schedule(function () printed(lines) end)
    end,
    stderr = function (_, data) if data then table.insert(stderr, data) end end
  }, function (out)
    vim.schedule(function () exited(out.code, vim.trim(table.concat(stderr))) end)
  end)
  if ok then return proc end
  notify.error("couldn't start claude: " .. tostring(proc))
end

--- Text already streamed stays, but a reply cut off before its first header
--- isn't written: it is Claude thinking aloud, not code.
---@param job agent.gen.Job
local function stop(job)
  local phase = job.phase
  if phase.kind ~= "running" then return end
  local ok, err = pcall(phase.parser.finish, false)
  finish(job, ok and { kind = "stopped" } or { kind = "failed", err = tostring(err) })
end

---@param job agent.gen.Job
---@return table<string, table>
local function map_stop(job)
  return util.map_keys(job.buf, vim.tbl_map(function (lhs)
    return { lhs = lhs, rhs = function () stop(job) end, desc = "agent: stop generating" }
  end, STOP_KEYS))
end

---@param job agent.gen.Job
---@return integer?
local function mark_pending(job)
  local a = target.anchor(job.buf, job.ns, job.target)
  if a.kind == "replace" then
    return vim.api.nvim_buf_set_extmark(job.buf, job.ns, a.first, 0, {
      end_row = a.last + 1,
      end_col = 0,
      hl_group = "AgentGeneratePending",
      hl_eol = true
    })
  end
  return nil
end

---@param job agent.gen.Job
---@return agent.gen.View
local function start_view(job)
  return view.new({
    ns = job.ns,
    origin_win = job.win,
    origin_buf = job.buf,
    subject = prompt.subject(job.request),
    spot = function ()
      local running = job.phase
      if running.kind ~= "running" then return nil end
      place.look(job)
      local now = running.now
      if now.kind == "writing" then
        local row = util.text_pos_opt(now.region.buf, job.ns, now.region.stop)
        return row and { buf = now.region.buf, row = row, label = "writing" }
      end
      local row = util.text_pos_opt(job.buf, job.ns, target.first_id(job.target))
      return row and { buf = job.buf, row = row, label = now.label }
    end
  })
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
local function watch_keys(job, running)
  vim.on_key(function (_, typed)
    if typed ~= "" and not STOP_TYPED[typed] then running.typed = true end
  end, job.ns)
end

---@param job agent.gen.Job
---@return agent.gen.Running
local function begin(job)
  ---@type agent.gen.Running
  local running
  running = {
    kind = "running",
    message = "whole",
    parser = stream.parser({
      strip_fences = vim.bo[job.buf].filetype ~= "markdown",
      default = { kind = "here" },
      on_block = function (dest, note) return open_block(job, running, dest, note) end,
      on_unreadable = function (line) running.view:push("failed", "unreadable header: " .. line) end,
      on_stray = function (line) running.view:push("failed", "no header after a tool call: " .. line) end
    }),
    view = start_view(job),
    saved_maps = map_stop(job),
    tools = {},
    now = THINKING,
    typed = false,
    pending = mark_pending(job),
    transcript = log.transcript(util.buf_name(job.buf))
  }
  job.phase = running
  watch_keys(job, running)
  return running
end

---@param ask    agent.gen.TypedAsk | agent.gen.FixAsk
---@param anchor agent.gen.Anchor
---@return string
local function task_of(ask, anchor)
  if ask.kind == "fix" then return prompt.fix_task(ask.fix, anchor) end
  return ask.text
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
---@param ask     agent.gen.Ask
---@param hovers  string[]
local function send(job, running, ask, hovers)
  local anchor = target.anchor(job.buf, job.ns, job.target)
  local window = prompt.window(anchor, vim.api.nvim_buf_line_count(job.buf))
  place.track(job, window.from, window.to, anchor)
  local task = task_of(ask, anchor)
  local msg = prompt.user_message({
    cwd = job.cwd, buf = job.buf, anchor = anchor, window = window, focus = focus(job.request, job.target), request = job.request,
    task = task, hovers = hovers
  })
  running.ask = task
  job.proc:write(vim.json.encode({ type = "user", message = { role = "user", content = msg } }) .. "\n")
  job.proc:write(nil)
end

---@async
---@param job agent.gen.Job
---@return agent.gen.Ask?
local function ask_for(job)
  local request = job.request
  if request.kind == "fix" then return { kind = "fix", fix = request } end
  local label = request.kind == "follow_up" and "Follow up"
    or job.target.kind == "replace" and "Rewrite"
    or "Generate"
  local _, row = target.rows(target.anchor(job.buf, job.ns, job.target))
  local opts = { win = job.win, buf = job.buf, row = row, label = label }
  ---@param callback fun(text: string?)
  local function open(callback)
    job.phase = { kind = "asking", box = ask_box.ask(opts, callback) }
  end
  local text = vim.async.await(1, open) --[[@as string?]]
  if not text then return nil end
  return { kind = "typed", text = text }
end

--- `hovers` starts before this task so its requests go out at the keypress,
--- not once the ask is typed.
---@async
---@param job    agent.gen.Job
---@param hovers agent.gen.Hovers
local function prepare(job, hovers)
  local ask = ask_for(job)
  if job.phase.kind == "done" or not ask then
    hover.cancel(hovers)
    finish(job, { kind = "cancelled" })
    return
  end
  local running = begin(job)
  local found = hover.wait(hovers, HOVER_WAIT_MS)
  if job.phase ~= running then return end
  send(job, running, ask, found)
end

---@param request agent.gen.Request
local function start(request)
  if ask_box.current() then
    notify.warn("finish or cancel the open prompt first")
    return
  end
  local buf = vim.api.nvim_get_current_buf()
  if jobs[buf] then
    notify.warn("already generating in this buffer. <Esc> or <C-c> stops it")
    return
  end
  if not vim.bo[buf].modifiable then
    notify.warn("buffer isn't modifiable")
    return
  end
  local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  hunks.reload_changed(buf)
  if not vim.deep_equal(before, vim.api.nvim_buf_get_lines(buf, 0, -1, false)) then
    notify.warn(("%s changed on disk and was reloaded. Ask again"):format(util.buf_name(buf)))
    return
  end
  job_count = job_count + 1
  local ns = vim.api.nvim_create_namespace("agent_generate_" .. job_count)
  local at, cwd = target.for_request(buf, ns, request), vim.fn.getcwd()
  ---@type agent.gen.Job
  local job
  local proc = spawn(cwd, prompt.command(config.generate.model, focus(request, at)),
    function (lines) on_lines(job, lines) end,
    function (code, msg) on_exit(job, code, msg) end)
  if not proc then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    return
  end
  job = {
    ns = ns,
    buf = buf,
    win = vim.api.nvim_get_current_win(),
    cwd = cwd,
    target = at,
    request = request,
    phase = { kind = "starting" },
    proc = proc,
    autocmd = vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
      buffer = buf,
      once = true,
      callback = function () finish(job, { kind = "cancelled" }) end
    }),
    bufs = {},
    regions = {},
    read = {}
  }
  jobs[buf] = job
  local hovers = hover.start(buf, (util.pos(buf, ns, target.first_id(at))))
  ---@async
  local function run() prepare(job, hovers) end
  local task = vim.async.run(run)
  task:on_complete(function (err)
    if err ~= nil then finish(job, { kind = "failed", err = task:traceback(err) }) end
  end)
end

--- Neovim ending on a signal unloads no buffers, so `BufUnload` isn't enough.
vim.api.nvim_create_autocmd("VimLeavePre", {
  group = vim.api.nvim_create_augroup("agent_generate_leave", { clear = true }),
  callback = function ()
    for _, job in pairs(jobs) do pcall(finish, job, { kind = "cancelled" }) end
  end
})

function M.generate()
  start({ kind = "ask" })
end

function M.fix()
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local diagnostics, context = {}, {}
  for _, d in ipairs(vim.diagnostic.get(0, { lnum = row })) do
    if d.lnum == row then
      table.insert(diagnostics, d)
    elseif util.diagnostic_last_row(d) >= row then
      table.insert(context, d)
    end
  end
  if #diagnostics + #context == 0 then
    notify.info("no diagnostics on this line")
    return
  end
  start({ kind = "fix", row = row, diagnostics = diagnostics, context = context })
end

--- A pending hunk under the cursor is what a follow-up reworks.
---@param buf integer
---@return agent.gen.FollowTarget?
local function hunk_target(buf)
  if target.in_visual() then return nil end
  local p = hunks.under_cursor(buf)
  if not p then return nil end
  if p.kind == "deletion" then return { kind = "gap", before = p.first } end
  return { kind = "lines", first = p.first, last = p.stop - 1 }
end

--- With no span left, a selection is what it reworks.
---@param span agent.gen.NoSpan | agent.gen.GoneSpan | agent.gen.SpanAt
---@return agent.gen.FollowTarget
local function span_target(span)
  if span.kind == "at" then return { kind = "lines", first = span.first, last = span.last } end
  return { kind = "here" }
end

function M.follow_up()
  local buf = vim.api.nvim_get_current_buf()
  local earlier = history.get(buf)
  local turns = earlier and vim.list_slice(earlier.turns) or {}
  local on_hunk = hunk_target(buf)
  if on_hunk then return start({ kind = "follow_up", turns = turns, at = on_hunk }) end
  if not earlier then
    notify.info(NO_HISTORY)
    return
  end
  local span = history.span(buf)
  if span.kind == "gone" and not target.in_visual() then
    notify.info(SPAN_GONE)
    return
  end
  start({ kind = "follow_up", turns = turns, at = span_target(span) })
end

--- The current buffer's last run, or the latest anywhere.
function M.show_log()
  log.open(vim.api.nvim_get_current_buf())
end

---@return string pending hunks across loaded buffers, `±3`, or empty
function M.statusline()
  return hunks.statusline()
end

return M
