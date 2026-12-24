--- Turns Claude's streamed reply into edit blocks. Pure: no buffers or IO.
---@class AgentGenerateStream
local M = {}

--- `here` is the cursor or the selection: the target decides which.
--- One without a `path` is in the current file.
---@alias agent.gen.Dest
---| agent.gen.HereDest
---| agent.gen.AfterDest
---| agent.gen.AfterInDest
---| agent.gen.AppendDest
---| agent.gen.NewDest
---| agent.gen.ReplaceDest
---| agent.gen.ReplaceInDest

---@class agent.gen.HereDest
---@field kind "here"

---@class agent.gen.AfterDest
---@field kind "after"
---@field line integer

---@class agent.gen.AfterInDest
---@field kind "after_in"
---@field line integer
---@field path string

---@class agent.gen.AppendDest
---@field kind "append"
---@field path string

---@class agent.gen.NewDest
---@field kind "new"
---@field path string

---@class agent.gen.ReplaceDest
---@field kind  "replace"
---@field first integer
---@field last  integer

---@class agent.gen.ReplaceInDest
---@field kind  "replace_in"
---@field first integer
---@field last  integer
---@field path  string

---@param digits? string
---@return integer?
local function line_number(digits)
  return digits and tonumber(digits)
end

---@param body string a header without its `@@ `
---@return agent.gen.Dest?
local function replace_header(body)
  local first, last, rest = body:match("^replace lines? (%d+)%-(%d+)(.*)$")
  if not first then
    first, rest = body:match("^replace lines? (%d+)(.*)$")
    last = first
  end
  local from, to = line_number(first), line_number(last)
  if not (from and to and rest) then return nil end
  if rest == "" then return { kind = "replace", first = from, last = to } end
  local path = rest:match("^ of (.+)$")
  if path then return { kind = "replace_in", first = from, last = to, path = path } end
  return nil
end

---@param note string
---@return string?
local function clean_note(note)
  local text = vim.trim(note)
  text = vim.trim(text:match("^`(.*)`$") or text)
  return text ~= "" and text or nil
end

--- The note starts at the first `#` after a space, so a `#` inside a path
--- stays in it while `path #why` still loses its note from the path.
---@param body string
---@return string head, string? note
local function split_spaced(body)
  local s, e = body:find("%s+#")
  if not (s and e) then return body, nil end
  return body:sub(1, s - 1), clean_note(body:sub(e + 1))
end

--- For a note not set off by spaces: `3-4#why`.
---@param body string
---@return string? head, string? note
local function split_bare(body)
  local s = body:find("#", 1, true)
  if not s then return nil end
  return vim.trim(body:sub(1, s - 1)), clean_note(body:sub(s + 1))
end

---@param body string a header without its `@@ ` or note
---@return agent.gen.Dest?
local function dest_of(body)
  if body == "cursor" or body == "selection" then return { kind = "here" } end
  local digits, path = body:match("^after line (%d+) of (.+)$")
  local line = line_number(digits)
  if line and path then return { kind = "after_in", line = line, path = path } end
  line = line_number(body:match("^after line (%d+)$"))
  if line then return { kind = "after", line = line } end
  path = body:match("^end of (.+)$")
  if path then return { kind = "append", path = path } end
  path = body:match("^new file (.+)$")
  if path then return { kind = "new", path = path } end
  return replace_header(body)
end

--- `@@ <dest> # <note>`: the note says why, in a few words.
---@param line string
---@return agent.gen.Dest? dest, string? note
function M.header(line)
  local body = line:match("^@@ (.-)%s*$")
  if not body then return nil end
  local head, note = split_spaced(body)
  local dest = dest_of(head)
  if dest then return dest, note end
  local bare_head, bare_note = split_bare(body)
  dest = bare_head and dest_of(bare_head)
  if dest then return dest, bare_note end
  return nil
end

---@param dest agent.gen.Dest
---@param here string
---@return string
local function format_dest(dest, here)
  if dest.kind == "here" then return "@@ " .. here end
  if dest.kind == "after" then return "@@ after line " .. dest.line end
  if dest.kind == "after_in" then return ("@@ after line %d of %s"):format(dest.line, dest.path) end
  if dest.kind == "append" then return "@@ end of " .. dest.path end
  if dest.kind == "replace" then return ("@@ replace lines %d-%d"):format(dest.first, dest.last) end
  if dest.kind == "replace_in" then return ("@@ replace lines %d-%d of %s"):format(dest.first, dest.last, dest.path) end
  return "@@ new file " .. dest.path
end

--- The inverse of `header`.
---@param dest  agent.gen.Dest
---@param here  string the header word for `here`: "cursor" or "selection"
---@param note? string
---@return string
function M.format(dest, here, note)
  local header = format_dest(dest, here)
  return note and (header .. " # " .. note) or header
end

---@param dest agent.gen.Dest
---@return boolean
function M.replaces_lines(dest)
  return dest.kind == "replace" or dest.kind == "replace_in"
end

--- Blocks placed after existing code keep their leading blank lines, which
--- separate them from the code above, and so do blocks over numbered lines,
--- whose first line may be a blank one being kept.
---@param dest agent.gen.Dest
---@return boolean
function M.keeps_leading_blanks(dest)
  return dest.kind == "after" or dest.kind == "after_in" or dest.kind == "append" or M.replaces_lines(dest)
end

---@param dest agent.gen.Dest
---@param here string what `here` means for this target
---@return string
function M.describe(dest, here)
  if dest.kind == "here" then return here end
  if dest.kind == "after" then return "after line " .. dest.line end
  if dest.kind == "after_in" then return ("%s after line %d"):format(vim.fs.basename(dest.path), dest.line) end
  if dest.kind == "append" then return "end of " .. vim.fs.basename(dest.path) end
  if dest.kind == "replace" then return ("lines %d-%d"):format(dest.first, dest.last) end
  if dest.kind == "replace_in" then
    return ("%s lines %d-%d"):format(vim.fs.basename(dest.path), dest.first, dest.last)
  end
  return "new file " .. vim.fs.basename(dest.path)
end

--- Text passes through once a later chunk shows it isn't the end: a leading
--- fence line, leading blank lines and a trailing fence or blank lines never
--- reach the buffer. The spaces a line starts with come with what follows them.
---@param strip_fences  boolean
---@param strip_leading boolean
---@return fun(delta: string?): string
function M.filter(strip_fences, strip_leading)
  local held = ""
  local at_start = true
  local tail = strip_fences and "^(.-)(\n[ \t]*`*\n*)$" or "^(.-)(\n[ \t]*\n*)$"
  return function (delta)
    local text = held .. (delta or "")
    held = ""
    while at_start do
      local nl = text:find("\n", 1, true)
      local line = nl and text:sub(1, nl - 1) or text
      local blank = line:match("^[ \t]*$") ~= nil
      if not nl and delta and line:match("^[ \t]*`") then
        held = text
        return ""
      end
      local dropped = blank and strip_leading or strip_fences and line:match("^[ \t]*```") ~= nil
      if dropped then text = nl and text:sub(nl + 1) or "" end
      if text == "" then return "" end
      at_start = dropped
    end
    local body, rest = text:match(tail)
    if not (body and rest) then return text end
    if delta then
      held = rest
      return body
    end
    local ticks = #rest:gsub("[^`]", "")
    return (ticks == 1 or ticks == 2) and body .. rest:gsub("\n+$", "") or body
  end
end

local TAGS = { "<selection>", "</selection>", "<cursor/>" }

---@param text string
---@return boolean exact, boolean prefix
local function tag_match(text)
  local t = vim.trim(text)
  for _, tag in ipairs(TAGS) do
    if t == tag then return true, true end
    if t ~= "" and tag:sub(1, #t) == t and text:match("^%s*<") then return false, true end
  end
  return false, false
end

--- Where a block landed. The parser holds it for as long as it is open.
---@class agent.gen.OpenBlock
---@field landed agent.gen.Dest
---@field write  fun(text: string): boolean false when its place is gone: the block ends there
---@field close  fun()

---@class agent.gen.Parser
---@field feed        fun(delta: string)
---@field new_message fun(): boolean false when the last one had a block and no tool call after it, so this one repeats it or goes on with it
---@field interrupt   fun() a tool call: nothing before it goes on after it
---@field finish      fun(complete: boolean) false when stopped: a last header line may be cut short
---@field abandon     fun() closes the open block as it is

---@class agent.gen.ParserOpts
---@field strip_fences  boolean
---@field default       agent.gen.Dest
---@field on_block      fun(dest: agent.gen.Dest, note: string?): agent.gen.OpenBlock? nil to reject it
---@field on_unreadable fun(line: string) a header line that names no place
---@field on_stray      fun(line: string) the first line of the text with no header a reply ends with

---@class agent.gen.ProseMode
---@field kind "prose"
---@field text string

---@class agent.gen.BlockMode
---@field kind   "block"
---@field block  agent.gen.OpenBlock
---@field filter fun(delta: string?): string

--- After an interruption, before the next header.
---@class agent.gen.BetweenMode
---@field kind "between"
---@field text string

---@class agent.gen.SkipMode
---@field kind "rejected"

---@type agent.gen.SkipMode
local REJECTED = { kind = "rejected" }

---@param line string
---@return boolean whether it is a header or the start of one
local function is_heading(line)
  return line == "@" or line == "@@" or line:sub(1, 3) == "@@ "
end

--- Header lines (`@@ ...`) start blocks. Text before the first header, or
--- after a tool call, is held as prose, since Claude may think aloud around
--- reading files. It is dropped when a header or a tool call follows. A reply
--- that ends with it makes it a `default` block if it never had a header, and
--- reports it as stray after a tool call. Lines holding only a <selection> tag are
--- Claude echoing the prompt's markup and are dropped. `on_block` returning
--- nil rejects the block: its text is dropped until the next header, as is the
--- text after a header that doesn't parse. Where the block landed decides
--- whether leading blank lines are kept.
---@param opts agent.gen.ParserOpts
---@return agent.gen.Parser
function M.parser(opts)
  local pending = ""
  local mid_line = false
  ---@type agent.gen.ProseMode | agent.gen.BlockMode | agent.gen.BetweenMode | agent.gen.SkipMode
  local mode = { kind = "prose", text = "" }

  local function abandon()
    local last = mode
    mode = REJECTED
    if last.kind == "block" then last.block.close() end
  end

  ---@param delta? string nil at the block's end
  local function write(delta)
    if mode.kind ~= "block" then return end
    local out = mode.filter(delta)
    if out ~= "" and not mode.block.write(out) then abandon() end
  end

  local function close_block()
    if mode.kind ~= "block" then return end
    write(nil)
    abandon()
  end

  ---@param dest  agent.gen.Dest
  ---@param note? string
  local function start(dest, note)
    close_block()
    mode = REJECTED
    local block = opts.on_block(dest, note)
    if not block then return end
    mode = {
      kind = "block",
      block = block,
      filter = M.filter(opts.strip_fences, not M.keeps_leading_blanks(block.landed))
    }
  end

  ---@param line string
  local function header_line(line)
    local dest, note = M.header(line)
    if dest then
      start(dest, note)
      return
    end
    close_block()
    mode = REJECTED
    opts.on_unreadable(line)
  end

  ---@param text string up to a line's end at most
  local function emit(text)
    if mode.kind == "block" then
      write(text)
    elseif mode.kind ~= "rejected" then
      mode.text = mode.text .. text
    end
  end

  ---@return boolean progressed
  local function step()
    local nl = pending:find("\n", 1, true)
    if not mid_line then
      if pending == "@" or pending == "@@" then return false end
      if not nl and vim.trim(pending) == "" then return false end
      local exact, prefix = tag_match(nl and pending:sub(1, nl - 1) or pending)
      if exact and nl then
        pending = pending:sub(nl + 1)
        return true
      end
      if prefix and not nl then return false end
      if pending:sub(1, 3) == "@@ " then
        if not nl then return false end
        local line = pending:sub(1, nl - 1)
        pending = pending:sub(nl + 1)
        header_line(line)
        return true
      end
    end
    if nl then
      emit(pending:sub(1, nl))
      pending = pending:sub(nl + 1)
      mid_line = false
      return true
    end
    if pending ~= "" then
      emit(pending)
      pending = ""
      mid_line = true
    end
    return false
  end

  --- Whatever `step` still holds is the start of a line.
  ---@param complete boolean
  local function end_line(complete)
    local line = pending
    pending, mid_line = "", false
    local _, tag = tag_match(line)
    if tag or line == "" or (is_heading(line) and not complete) then return end
    if line:sub(1, 3) == "@@ " then header_line(line) else emit(line) end
  end

  return {
    feed = function (delta)
      pending = pending .. delta
      while step() do end
    end,
    new_message = function ()
      if mode.kind == "block" or mode.kind == "rejected" then return false end
      mode.text, pending, mid_line = "", "", false
      return true
    end,
    interrupt = function ()
      end_line(true)
      if mode.kind == "prose" then
        mode.text = ""
      else
        close_block()
        ---@type agent.gen.BetweenMode
        local between = { kind = "between", text = "" }
        mode = between
      end
    end,
    finish = function (complete)
      end_line(complete)
      if mode.kind == "prose" and mode.text ~= "" and complete then
        local text = mode.text
        start(opts.default)
        emit(text)
      elseif mode.kind == "between" and complete then
        local line = vim.trim(mode.text):gsub("%s*\n.*", "")
        if line ~= "" then opts.on_stray(line) end
      end
      close_block()
    end,
    abandon = abandon
  }
end

---@class agent.gen.MessageEvent
---@field kind "message"

---@class agent.gen.TextEvent
---@field kind "text"
---@field text string

--- A tool call, whose input follows in `tool_input` events of the same
--- index until its `block_stop`.
---@class agent.gen.ToolEvent
---@field kind  "tool"
---@field index number
---@field name  string

---@class agent.gen.ToolInputEvent
---@field kind  "tool_input"
---@field index number
---@field json  string

---@class agent.gen.BlockStopEvent
---@field kind  "block_stop"
---@field index number

--- A message got a stop reason that doesn't cut it.
---@class agent.gen.WholeEvent
---@field kind "whole"

---@class agent.gen.ResultEvent
---@field kind   "result"
---@field result { kind: "ok" } | { kind: "failed", err: string }

--- By `stop_reason`, why a reply that didn't fail isn't whole. Claude Code may
--- have the model go on or start over in a new message after any of them, and
--- nothing tells the two apart, so the run ends there.
---@type table<string, string?>
local UNFINISHED = {
  max_tokens = "the reply was cut off at the output token limit",
  model_context_window_exceeded = "the reply was cut off at the context window limit",
  refusal = "claude declined to finish the reply"
}

---@param value unknown
---@return TypeGuard<string>
local function is_text(value)
  return type(value) == "string" and value ~= ""
end

--- An API error is a `success` result with `is_error` and its text in
--- `result`. The `error_*` subtypes have no `result`, but a list of `errors`.
---@param e table
---@return string
local function failure(e)
  if is_text(e.result) then return e.result end
  local errors = vim.tbl_filter(is_text, type(e.errors) == "table" and e.errors or {})
  if #errors > 0 then return table.concat(errors, "\n") end
  if is_text(e.subtype) and e.subtype ~= "success" then return e.subtype end
  return "claude gave no reason"
end

---@param stop_reason any
---@return agent.gen.ResultEvent?
local function unfinished(stop_reason)
  local err = UNFINISHED[stop_reason]
  return err and { kind = "result", result = { kind = "failed", err = err } } or nil
end

---@param e table
---@return agent.gen.ResultEvent
local function result_event(e)
  if e.is_error == true or e.subtype ~= "success" then
    return { kind = "result", result = { kind = "failed", err = failure(e) } }
  end
  return unfinished(e.stop_reason) or { kind = "result", result = { kind = "ok" } }
end

---@param ev table a Claude API streaming event
---@return agent.gen.MessageEvent | agent.gen.TextEvent | agent.gen.ToolEvent | agent.gen.ToolInputEvent | agent.gen.BlockStopEvent | agent.gen.WholeEvent | agent.gen.ResultEvent | nil
local function stream_event(ev)
  if ev.type == "message_start" then return { kind = "message" } end
  local delta = ev.delta
  if ev.type == "message_delta" and type(delta) == "table" and is_text(delta.stop_reason) then
    return unfinished(delta.stop_reason) or { kind = "whole" }
  end
  local index = ev.index
  if type(index) ~= "number" then return nil end
  if ev.type == "content_block_stop" then return { kind = "block_stop", index = index } end
  if ev.type == "content_block_start" then
    local block = ev.content_block
    if type(block) ~= "table" or block.type ~= "tool_use" or not is_text(block.name) then return nil end
    return { kind = "tool", index = index, name = block.name }
  end
  if ev.type ~= "content_block_delta" or type(delta) ~= "table" then return nil end
  if delta.type == "text_delta" and is_text(delta.text) then return { kind = "text", text = delta.text } end
  if delta.type == "input_json_delta" and is_text(delta.partial_json) then
    return { kind = "tool_input", index = index, json = delta.partial_json }
  end
  return nil
end

--- One line of `claude --output-format stream-json`, nil when there is
--- nothing in it to act on. Shapes: `SDKPartialAssistantMessage` and
--- `SDKResultMessage` in https://code.claude.com/docs/en/agent-sdk/typescript,
--- events in https://platform.claude.com/docs/en/build-with-claude/streaming
---@param line string
---@return agent.gen.MessageEvent | agent.gen.TextEvent | agent.gen.ToolEvent | agent.gen.ToolInputEvent | agent.gen.BlockStopEvent | agent.gen.WholeEvent | agent.gen.ResultEvent | nil
function M.event(line)
  local ok, e = pcall(vim.json.decode, line)
  if not ok or type(e) ~= "table" then return nil end
  if e.type == "result" then return result_event(e) end
  if e.type == "stream_event" and type(e.event) == "table" then return stream_event(e.event) end
  return nil
end

return M
