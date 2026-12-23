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
local SPAN_GONE = "the last generation's code is gone (deleted)"

---@class agent.gen.AskRequest
---@field kind "ask"

--- `diagnostics` start on `row`, the cursor row at the keypress. `context`
--- start above it and cover it. `main` is the first of either.
---@class agent.gen.FixRequest
---@field kind        "fix"
---@field row         integer
---@field diagnostics vim.Diagnostic[]
---@field context     vim.Diagnostic[]
---@field main        vim.Diagnostic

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
---@field hunk   agent.gen.WritingHunk

---@class agent.gen.Waiting
---@field kind "waiting"

---@class agent.gen.SentAsk
---@field kind "sent"
---@field ask  string

--- Waiting while the hovers come in, before the message goes to Claude.
---@alias agent.gen.Sent agent.gen.Waiting | agent.gen.SentAsk

---@class agent.gen.Running
---@field kind       "running"
---@field sent       agent.gen.Waiting | agent.gen.SentAsk
---@field view       agent.gen.View
---@field saved_maps table<string, table>
---@field tools      table<integer, { name: string, json: string }> tool calls being streamed, by content index
---@field now        agent.gen.Looking | agent.gen.Writing
---@field typed      boolean whether the user pressed a key since it started
---@field pending?   integer extmark highlighting the lines a rewrite replaces, until its first block lands
---@field transcript agent.gen.Transcript
---@field key_ns     integer

--- Until the box opens, and for a fix, which has nothing to ask.
---@class agent.gen.Starting
---@field kind "starting"

---@class agent.gen.Asking
---@field kind "asking"
---@field box  agent.gen.Box

---@class agent.gen.Done
---@field kind "done"

---@class agent.gen.Job
---@field ns       integer
---@field buf      integer
---@field win      integer
---@field cwd      string
---@field target   agent.gen.Target
---@field request  agent.gen.AskRequest | agent.gen.FixRequest | agent.gen.FollowUpRequest
---@field phase    agent.gen.Starting | agent.gen.Asking | agent.gen.Running | agent.gen.Done
---@field proc?    vim.SystemObj
---@field parser   agent.gen.Parser
---@field bufs     table<integer, agent.gen.BufState>
---@field regions  agent.gen.Block[]
---@field autocmd? integer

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
    local row = util.pos_opt(r.buf, job.ns, r.start)
    if row then
      -- Lines deleted from the end of the buffer leave the mark past it.
      row = math.min(row, vim.api.nvim_buf_line_count(r.buf) - 1)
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
  for buf in pairs(vim.tbl_extend("force", { [job.buf] = true }, job.bufs)) do
    if vim.api.nvim_buf_is_loaded(buf) then vim.api.nvim_buf_clear_namespace(buf, job.ns, 0, -1) end
  end
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
---@param pending table<integer, agent.gen.Placed[]>
local function settle(job, running, pending)
  vim.on_key(nil, running.key_ns)
  if vim.api.nvim_buf_is_loaded(job.buf) then
    pcall(util.restore_keys, job.buf, running.saved_maps)
    pcall(land, job, running)
  end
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
  if running.sent.kind ~= "sent" or #job.regions == 0 then return end
  history.record(job.buf, { ask = running.sent.ask, reply = reply_text(job) }, landed_span(job))
end

---@param job     agent.gen.Job
---@param running agent.gen.Running
local function leave_writing(job, running)
  local now = running.now
  if now.kind ~= "writing" then return end
  running.now = THINKING
  local ok, err = pcall(place.close, job, now.region, now.hunk)
  if not ok then notify.error("couldn't finish the last block: " .. tostring(err)) end
end

---@param result agent.gen.Result
---@return string
local function stop_reason(result)
  if result.err then return result.err end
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

---@param job    agent.gen.Job
---@param result agent.gen.Result
local function finish(job, result)
  local prev = job.phase
  if prev.kind == "done" then return end
  job.phase = { kind = "done" }
  if jobs[job.buf] == job then jobs[job.buf] = nil end
  if job.proc then pcall(job.proc.kill, job.proc, 15) end
  if job.autocmd then pcall(vim.api.nvim_del_autocmd, job.autocmd) end
  if prev.kind == "asking" then
    clear_marks(job)
    abandon_ask(prev.box, result)
    return
  end
  if prev.kind ~= "running" then
    clear_marks(job)
    if result.err then notify.error(result.err) end
    return
  end
  leave_writing(job, prev)
  log.record(job.buf, { transcript = prev.transcript, sent = prev.sent, steps = prev.view.steps, result = result })
  local pending = pending_by_buf(job, result.kind == "cancelled" and job.buf or nil)
  prev.view:close(result)
  settle(job, prev, pending)
  local ok, err = pcall(record, job, prev, result)
  if not ok then notify.error("couldn't remember this generation: " .. tostring(err)) end
  clear_marks(job)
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

---@param job   agent.gen.Job
---@param dest  agent.gen.Dest
---@param note? string
---@return agent.gen.Dest? landed
local function open_block(job, dest, note)
  local running = job.phase
  if running.kind ~= "running" then return nil end
  leave_writing(job, running)
  local region, hunk, err = place.open_block(job, dest, note)
  if not (region and hunk) then
    running.now = THINKING
    running.view:push("failed", stream.describe(dest, here_label(job)) .. ": " .. tostring(err))
    return nil
  end
  if region.dest.kind == "here" then clear_pending(job, running) end
  running.now = { kind = "writing", region = region, hunk = hunk }
  running.view:push("ok", landed_label(job, dest, region.dest))
  running.view:track(region.buf, (util.pos(region.buf, job.ns, region.start)))
  return region.dest
end

--- Its text is dropped until the next header, as it isn't known where it goes.
---@param job  agent.gen.Job
---@param line string
local function unreadable(job, line)
  local running = job.phase
  if running.kind ~= "running" then return end
  leave_writing(job, running)
  running.view:push("failed", "unreadable header: " .. line)
end

---@param job  agent.gen.Job
---@param text string
local function insert(job, text)
  local running = job.phase
  if running.kind ~= "running" or running.now.kind ~= "writing" then return end
  local now = running.now
  running.view:track(now.region.buf, place.insert(job, now.region, now.hunk, text))
end

---@param name  string
---@param input table
---@return string
local function tool_label(name, input)
  if name == "Read" and input.file_path then return "read " .. vim.fn.fnamemodify(input.file_path, ":~:.") end
  if name == "Grep" and input.pattern then return ("grep %q"):format(input.pattern) end
  if name == "Glob" and input.pattern then return "glob " .. input.pattern end
  return name:lower()
end

---@param job agent.gen.Job
---@param ev  table
local function on_stream_event(job, ev)
  local running = job.phase
  if running.kind ~= "running" then return end
  if ev.type == "message_start" then
    job.parser.new_message()
  elseif ev.type == "content_block_start" and ev.content_block and ev.content_block.type == "tool_use" then
    running.tools[ev.index] = { name = ev.content_block.name, json = "" }
    leave_writing(job, running)
    running.now = { kind = "looking", label = "looking" }
  elseif ev.type == "content_block_delta" and ev.delta then
    if ev.delta.type == "text_delta" then
      log.text(running.transcript, ev.delta.text)
      job.parser.feed(ev.delta.text)
    elseif ev.delta.type == "input_json_delta" and running.tools[ev.index] then
      running.tools[ev.index].json = running.tools[ev.index].json .. ev.delta.partial_json
    end
  elseif ev.type == "content_block_stop" and running.tools[ev.index] then
    local tool = running.tools[ev.index]
    running.tools[ev.index] = nil
    local ok, input = pcall(vim.json.decode, tool.json)
    local label = tool_label(tool.name, ok and type(input) == "table" and input or {})
    running.now = { kind = "looking", label = label }
    log.tool(running.transcript, label)
    running.view:push("ok", label)
  end
end

---@param job  agent.gen.Job
---@param line string
local function on_event(job, line)
  local ok, e = pcall(vim.json.decode, line)
  if not ok or type(e) ~= "table" then return end
  if e.type == "stream_event" and type(e.event) == "table" then
    on_stream_event(job, e.event)
  elseif e.type == "result" then
    if not e.is_error then job.parser.finish(true) end
    finish(job, e.is_error and { kind = "failed", err = tostring(e.result) } or { kind = "ok" })
  end
end

---@param job   agent.gen.Job
---@param lines string[]
local function on_lines(job, lines)
  for _, l in ipairs(lines) do
    if job.phase.kind == "done" then return end
    local ok, err = pcall(on_event, job, l)
    if not ok then finish(job, { kind = "failed", err = tostring(err) }) end
  end
end

---@param job  agent.gen.Job
---@param code integer
---@param msg  string
local function on_exit(job, code, msg)
  if code == 0 and job.phase.kind == "running" then
    local ok, err = pcall(job.parser.finish, true)
    if not ok then
      finish(job, { kind = "failed", err = tostring(err) })
      return
    end
  end
  if code ~= 0 then
    finish(job, { kind = "failed", err = ("claude exited %d%s"):format(code, msg ~= "" and (": " .. msg) or "") })
    return
  end
  finish(job, { kind = "ok" })
end

---@param job agent.gen.Job
---@return agent.gen.Focus
local function focus(job)
  if job.request.kind == "fix" then return "fix" end
  return job.target.kind == "replace" and "rewrite" or "cursor"
end

---@param job agent.gen.Job
local function spawn(job)
  local partial = ""
  local stderr = {}
  local ok, proc = pcall(vim.system, prompt.command(config.generate.model, focus(job)), {
    stdin = true,
    text = true,
    cwd = job.cwd,
    stdout = function (_, data)
      local lines
      if data then
        lines = vim.split(partial .. data, "\n", { plain = true })
        partial = table.remove(lines)
      else
        lines = { partial }
        partial = ""
      end
      vim.schedule(function () on_lines(job, lines) end)
    end,
    stderr = function (_, data) if data then table.insert(stderr, data) end end
  }, function (out)
    vim.schedule(function () on_exit(job, out.code, vim.trim(table.concat(stderr))) end)
  end)
  if not ok then
    finish(job, { kind = "failed", err = "couldn't start claude: " .. tostring(proc) })
    return
  end
  job.proc = proc
end

--- Text already streamed stays, but a reply cut off before its first header
--- isn't written: it is Claude thinking aloud, not code.
---@param job agent.gen.Job
local function stop(job)
  if job.phase.kind ~= "running" then return end
  local ok, err = pcall(job.parser.finish, false)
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
      local now = running.now
      if now.kind == "writing" then
        local row = util.pos_opt(now.region.buf, job.ns, now.region.stop)
        return row and { buf = now.region.buf, row = row, label = "writing" }
      end
      local row = util.pos_opt(job.buf, job.ns, target.first_id(job.target))
      return row and { buf = job.buf, row = row, label = now.label }
    end
  })
end

---@param running agent.gen.Running
local function watch_keys(running)
  vim.on_key(function (_, typed)
    if typed ~= "" and not STOP_TYPED[typed] then running.typed = true end
  end, running.key_ns)
end

---@param job agent.gen.Job
---@return agent.gen.Running
local function begin(job)
  ---@type agent.gen.Running
  local running = {
    kind = "running",
    sent = { kind = "waiting" },
    view = start_view(job),
    saved_maps = map_stop(job),
    tools = {},
    now = THINKING,
    typed = false,
    pending = mark_pending(job),
    transcript = log.transcript(util.buf_name(job.buf)),
    key_ns = vim.api.nvim_create_namespace("agent_generate_keys_" .. job.ns)
  }
  job.phase = running
  watch_keys(running)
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
  place.track(job, job.buf, window.from, window.to)
  local task = task_of(ask, anchor)
  local msg = prompt.user_message({
    cwd = job.cwd, buf = job.buf, anchor = anchor, window = window, focus = focus(job), request = job.request,
    task = task, hovers = hovers
  })
  running.sent = { kind = "sent", ask = task }
  local proc = assert(job.proc)
  proc:write(vim.json.encode({ type = "user", message = { role = "user", content = msg } }) .. "\n")
  proc:write(nil)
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
  job_count = job_count + 1
  local ns = vim.api.nvim_create_namespace("agent_generate_" .. job_count)
  ---@type agent.gen.Job
  local job
  job = {
    ns = ns,
    buf = buf,
    win = vim.api.nvim_get_current_win(),
    cwd = vim.fn.getcwd(),
    target = target.for_request(buf, ns, request),
    request = request,
    phase = { kind = "starting" },
    parser = stream.parser({
      strip_fences = vim.bo[buf].filetype ~= "markdown",
      default = { kind = "here" },
      on_block = function (dest, note) return open_block(job, dest, note) end,
      on_unreadable = function (line) unreadable(job, line) end,
      on_text = function (text) insert(job, text) end
    }),
    bufs = {},
    regions = {}
  }
  jobs[buf] = job
  job.autocmd = vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    buffer = buf,
    once = true,
    callback = function () finish(job, { kind = "cancelled" }) end
  })
  spawn(job)
  if job.phase.kind == "done" then return end
  local hovers = hover.start(buf, (util.pos(buf, ns, target.first_id(job.target))))
  ---@async
  local function run() prepare(job, hovers) end
  local task = vim.async.run(run)
  task:on_complete(function (err)
    if err ~= nil then finish(job, { kind = "failed", err = task:traceback(err) }) end
  end)
end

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
  local main = diagnostics[1] or context[1]
  if not main then
    notify.info("no diagnostics on this line")
    return
  end
  start({ kind = "fix", row = row, diagnostics = diagnostics, context = context, main = main })
end

--- A pending hunk under the cursor is what a follow-up reworks.
---@param buf integer
---@return agent.gen.FollowTarget?
local function hunk_target(buf)
  if target.in_visual() then return nil end
  local p = hunks.under_cursor(buf)
  if not p then return nil end
  if p.hunk.kind == "deletion" then return { kind = "gap", before = p.first } end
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
