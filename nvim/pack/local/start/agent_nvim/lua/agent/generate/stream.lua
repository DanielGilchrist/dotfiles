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
--- reach the buffer.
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
    if at_start then
      if strip_leading then text = text:gsub("^[ \t]*\n", ""):gsub("^\n+", "") end
      if strip_fences and text:match("^[ \t]*`") then
        local nl = text:find("\n", 1, true)
        local fence = text:match("^[ \t]*```") ~= nil
        if not nl and delta then
          held = text
          return ""
        end
        if fence then text = nl and text:sub(nl + 1):gsub("^\n+", "") or "" end
      end
      if text == "" then return "" end
      at_start = false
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

---@class agent.gen.Parser
---@field feed        fun(delta: string)
---@field new_message fun()
---@field finish      fun(complete: boolean) false when stopped: a last header line may be cut short

---@class agent.gen.ParserOpts
---@field strip_fences  boolean
---@field default       agent.gen.Dest
---@field on_block      fun(dest: agent.gen.Dest, note: string?): agent.gen.Dest? where the block landed, nil to reject it
---@field on_unreadable fun(line: string) a header line that names no place
---@field on_text       fun(text: string)

---@class agent.gen.ProseMode
---@field kind "prose"
---@field text string

---@class agent.gen.BlockMode
---@field kind   "block"
---@field filter fun(delta: string?): string

---@class agent.gen.SkipMode
---@field kind "rejected" | "finished"

--- Header lines (`@@ ...`) start blocks. Text before the first header is
--- held as prose, since Claude may think aloud before reading files. It is
--- dropped when a header follows, and becomes a `default` block if the reply
--- never has one. Lines holding only a <selection> tag are Claude echoing
--- the prompt's markup and are dropped. `on_block` returning nil rejects the
--- block: its text is dropped until the next header, as is the text after a
--- header that doesn't parse. What `on_block` returns decides whether
--- leading blank lines are kept.
---@param opts agent.gen.ParserOpts
---@return agent.gen.Parser
function M.parser(opts)
  local pending = ""
  local mid_line = false
  ---@type agent.gen.ProseMode | agent.gen.BlockMode | agent.gen.SkipMode
  local mode = { kind = "prose", text = "" }

  local function flush_block()
    if mode.kind ~= "block" then return end
    local out = mode.filter(nil)
    if out ~= "" then opts.on_text(out) end
  end

  ---@param dest  agent.gen.Dest
  ---@param note? string
  local function start(dest, note)
    flush_block()
    local landed = opts.on_block(dest, note)
    if landed then
      mode = { kind = "block", filter = M.filter(opts.strip_fences, not M.keeps_leading_blanks(landed)) }
    else
      mode = { kind = "rejected" }
    end
  end

  ---@param line string
  local function reject(line)
    flush_block()
    mode = { kind = "rejected" }
    opts.on_unreadable(line)
  end

  ---@param line string
  local function header_line(line)
    local dest, note = M.header(line)
    if dest then
      start(dest, note)
    else
      reject(line)
    end
  end

  ---@param text string
  local function emit(text)
    if mode.kind == "prose" then
      mode.text = mode.text .. text
    elseif mode.kind == "block" then
      local out = mode.filter(text)
      if out ~= "" then opts.on_text(out) end
    end
  end

  ---@return boolean progressed
  local function step()
    local nl = pending:find("\n", 1, true)
    if not mid_line then
      if pending == "@" or pending == "@@" then return false end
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

  return {
    feed = function (delta)
      pending = pending .. delta
      while step() do end
    end,
    new_message = function ()
      if mode.kind ~= "prose" then return end
      mode.text, pending, mid_line = "", "", false
    end,
    finish = function (complete)
      local _, tag = tag_match(pending)
      if not mid_line and pending:sub(1, 3) == "@@ " then
        if complete then header_line(pending) end
      elseif pending ~= "" and not tag then
        emit(pending)
      end
      pending = ""
      if mode.kind == "prose" and mode.text ~= "" and complete then
        local text = mode.text
        start(opts.default)
        emit(text)
      end
      flush_block()
      mode = { kind = "finished" }
    end
  }
end

return M
