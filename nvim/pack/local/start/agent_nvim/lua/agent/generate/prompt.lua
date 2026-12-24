local hunks = require("agent.generate.hunks")
local target = require("agent.generate.target")
local util = require("agent.generate.util")

--- What Claude is sent. Reads buffers, changes nothing.
---@class AgentGeneratePrompt
local M = {}

local CURSOR = "<cursor/>"
local CURSOR_PEEK_CHARS = 12
local MAX_LINES = 3000
local DIAGNOSTIC_RADIUS = 40
local TOOLS = "Read,Grep,Glob"
--- Without a path scope the read tools reach anywhere on disk, so text in a
--- file Claude reads could steer it into copying secrets into the project.
local SCOPED_TOOLS = "Read(./**),Grep(./**),Glob(./**)"
local SUBJECT_CHARS = 60
local SEVERITY = vim.diagnostic.severity --[[@as table<vim.diagnostic.Severity, string>]]

---@class agent.gen.Window
---@field from integer 0-based
---@field to   integer 0-based, inclusive

---@class agent.gen.Message
---@field cwd     string
---@field buf     integer
---@field anchor  agent.gen.Anchor
---@field focus   agent.gen.Focus
---@field window  agent.gen.Window
---@field request agent.gen.Request
---@field task    string
---@field hovers  string[]

--- What the reply centres on: the cursor, a selection to rewrite, or a
--- selection whose diagnostics to fix, which may be fixed elsewhere.
---@alias agent.gen.Focus "cursor" | "rewrite" | "fix"

--- A concrete path in the header forms: given a placeholder such as PATH,
--- Claude wrote headers naming a file `PATH`.
--- A copied placeholder is refused when the block is placed, where a
--- real-looking example path copied literally would create that file.
local EXAMPLE_PATH = "<path>"
local SELECTION_HEADER = "`@@ selection`  replace the lines between <selection> and </selection>"
local CURSOR_HEADER = "`@@ cursor`  insert where " .. CURSOR .. " is (the Cursor line says where)"
local REWRITE_RULE = "The selected lines are the main target: replace them with one `@@ selection` block unless the"
  .. " task says to leave them. An empty `@@ selection` block deletes them, such as when the code moves elsewhere."
  .. " Never use `replace lines` for lines inside <selection>."
local EXISTS_RULE = "Every method, function and type your code calls must already exist (check with Grep or Read)"
  .. " or be defined in another block of this reply."

---@param focus agent.gen.Focus
---@return string
local function system_prompt(focus)
  local lines = {
    "You edit code in the user's editor. Reply only with edit blocks: no prose before, between or after them.",
    "A block is a header line, then the code with full indentation and no markdown fences. Headers, where N and M"
      .. " are line numbers and " .. EXAMPLE_PATH .. " is replaced by the real path of the file you mean, relative"
      .. " to the project root, without the angle brackets:",
    focus == "cursor" and CURSOR_HEADER or SELECTION_HEADER,
    "`@@ after line N`  insert new lines after line N of the current file",
    ("`@@ after line N of %s`  insert new lines after line N of another existing file"):format(EXAMPLE_PATH),
    "`@@ replace lines N-M`  replace lines N to M of the current file with the block (`replace lines N`: line N alone)",
    ("`@@ replace lines N-M of %s`  replace lines N to M of another existing file with the block"):format(EXAMPLE_PATH),
    ("`@@ end of %s`  append to another existing file"):format(EXAMPLE_PATH),
    ("`@@ new file %s`  create a file that doesn't exist yet, once: write all of a new file's code in one block"):format(EXAMPLE_PATH),
    "A `replace lines N-M` block is only the new text for lines N to M. Lines above N and below M stay, so never"
      .. " repeat them, such as the header of the function the lines are in. To change that header too, start the"
      .. " range at its line. For example, given",
    "7\tfunction M.size(xs)",
    "8\t  return #xs",
    "9\tend",
    "a guard for nil is",
    "@@ replace lines 8-8 # return 0 when there is no list",
    "  if not xs then return 0 end",
    "  return #xs",
    "and not a block that starts with `function M.size(xs)`.",
    "Every header ends with ` # ` and a note, which is required: plain text on why the block changes what it does,"
      .. " at most 70 characters, no trailing period. The note is never part of the code. For example:"
      .. " `@@ replace lines 7-9 # use ClockInTime instead of the helper`.",
    "Line numbers are those shown in <file>, or by the Read tool for other files, before any of your blocks:"
      .. " don't adjust them for lines your earlier blocks add or remove. A `replace lines` block with no code"
      .. " deletes the lines. Replace each line at most once, and only lines outside <selection>."
      .. " The " .. CURSOR .. ", <selection> and </selection> tags aren't part of the file.",
    "When you move, extract or rename code, also update every use of it with `replace lines` blocks, and delete"
      .. " or replace what became dead or duplicated, in the current file and in other files. Read a file before"
      .. " replacing its lines.",
    "Use as many blocks as the task needs. When your code uses a method, function, type or constant that doesn't"
      .. " exist yet, also write its definition in its own block: in the current file after the enclosing"
      .. " definition ends, or in a new file where this project would put it. Start a block placed after existing"
      .. " code with a blank line when one is needed to separate it.",
    EXISTS_RULE,
    "Read, Grep and Glob are available to look at other files. Do all reading before writing the first block.",
    "Match the project's conventions."
  }
  if focus == "rewrite" then table.insert(lines, REWRITE_RULE) end
  return table.concat(lines, "\n")
end

---@param model string
---@param focus agent.gen.Focus
---@return string[]
function M.command(model, focus)
  return {
    "claude", "-p",
    "--model", model,
    "--input-format", "stream-json",
    "--output-format", "stream-json",
    "--verbose", "--include-partial-messages",
    "--no-session-persistence",
    "--strict-mcp-config",
    "--setting-sources", "",
    "--tools", TOOLS,
    "--allowedTools", SCOPED_TOOLS,
    "--system-prompt", system_prompt(focus)
  }
end

---@param anchor     agent.gen.Anchor
---@param line_count integer
---@return agent.gen.Window
function M.window(anchor, line_count)
  local first, last = target.rows(anchor)
  local mid = math.floor((first + last) / 2)
  local from = math.max(0, math.min(first, mid - math.floor(MAX_LINES / 2)))
  return { from = from, to = math.min(line_count - 1, math.max(last, from + MAX_LINES - 1)) }
end

--- The system prompt is fixed when claude starts, so a selection whose lines
--- were all deleted before sending is still shown as one, empty, keeping the
--- rewrite rules true.
---@param focus agent.gen.Focus
---@return string
local function gap_marker(focus)
  if focus == "rewrite" or focus == "fix" then return "<selection>\n</selection>" end
  return CURSOR
end

--- Numbered like Claude's Read tool output, so `after line N` means the same
--- in this file as in files it reads.
---@param buf    integer
---@param anchor agent.gen.InsertAnchor | agent.gen.GapAnchor | agent.gen.ReplaceAnchor
---@param window agent.gen.Window
---@param focus  agent.gen.Focus
---@return string
local function file_text(buf, anchor, window, focus)
  local gap = gap_marker(focus)
  local lines = vim.api.nvim_buf_get_lines(buf, window.from, window.to + 1, false)
  local out = {}
  for i, line in ipairs(lines) do
    local row = window.from + i - 1
    if anchor.kind == "insert" and row == anchor.row then
      line = line:sub(1, anchor.col) .. CURSOR .. line:sub(anchor.col + 1)
    end
    if anchor.kind == "gap" and row == anchor.before then table.insert(out, gap) end
    if anchor.kind == "replace" and row == anchor.first then table.insert(out, "<selection>") end
    table.insert(out, ("%d\t%s"):format(row + 1, line))
    if anchor.kind == "replace" and row == anchor.last then table.insert(out, "</selection>") end
  end
  if anchor.kind == "gap" and anchor.before == window.to + 1 then table.insert(out, gap) end
  return table.concat(out, "\n")
end

--- Said again outside the file text, so a tag inside a line isn't misread.
---@param buf    integer
---@param anchor agent.gen.InsertAnchor | agent.gen.GapAnchor | agent.gen.ReplaceAnchor
---@param focus  agent.gen.Focus
---@return string?
local function cursor_line(buf, anchor, focus)
  if anchor.kind == "gap" and (focus == "rewrite" or focus == "fix") then
    return "The selected lines were deleted before sending: the empty <selection> marks where they were."
  end
  if anchor.kind == "insert" then
    local line = util.line(buf, anchor.row)
    local ahead = vim.fn.strcharpart(line:sub(anchor.col + 1), 0, CURSOR_PEEK_CHARS)
    local where = ahead == "" and "at the end of the line" or ('before "%s"'):format(ahead)
    local column = vim.fn.strchars(line:sub(1, anchor.col)) + 1
    return ("Cursor: line %d, column %d (%s)"):format(anchor.row + 1, column, where)
  end
  if anchor.kind == "gap" and anchor.edge == "above" then
    return ("Cursor: on a line of its own before line %d"):format(anchor.before + 1)
  end
  if anchor.kind == "gap" and anchor.edge == "below" then
    return ("Cursor: on a line of its own after line %d, the last line"):format(anchor.before)
  end
  return nil
end

---@param d    vim.Diagnostic
---@param line integer 1-based, where the diagnostic starts now
---@return string
local function describe_diagnostic(d, line)
  local from = {}
  if d.source then table.insert(from, d.source) end
  if d.code then table.insert(from, tostring(d.code)) end
  local text = ("- line %d %s: %s"):format(line, SEVERITY[d.severity]:lower(), (d.message:gsub("\n", " ")))
  return #from > 0 and ("%s (%s)"):format(text, table.concat(from, " ")) or text
end

---@param buf integer
---@param row integer
---@return string[]
local function diagnostics_near(buf, row)
  local out = {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    if math.abs(d.lnum - row) <= DIAGNOSTIC_RADIUS then table.insert(out, describe_diagnostic(d, d.lnum + 1)) end
  end
  return out
end

--- Line numbers count from where the fix's first row is now, so edits made
--- since the keypress don't skew them.
---@param fix    agent.gen.FixRequest
---@param anchor agent.gen.Anchor
---@return string
function M.fix_task(fix, anchor)
  local shift = target.rows(anchor) - fix.row
  ---@param d vim.Diagnostic
  ---@return string
  local function described(d) return describe_diagnostic(d, d.lnum + shift + 1) end
  local lines = {}
  if #fix.diagnostics > 0 then
    table.insert(lines, "Fix these diagnostics on the selected lines:")
    vim.list_extend(lines, vim.tbl_map(described, fix.diagnostics))
  end
  if #fix.context > 0 then
    table.insert(lines, #fix.diagnostics > 0
      and "These diagnostics start earlier and also cover the selected lines:"
      or "Fix the selected lines' part in these diagnostics, which start earlier and cover them:")
    vim.list_extend(lines, vim.tbl_map(described, fix.context))
  end
  table.insert(lines, "Rewriting the selected lines is optional. When the fix belongs elsewhere, such as defining a"
    .. " missing function or method after the enclosing definition or in another file, or adding an import, write"
    .. " only those blocks and no `@@ selection` block: the selected lines then stay as they are. A `@@ selection`"
    .. " block replaces all of them. Never use `replace lines` for the selected lines.")
  return table.concat(lines, "\n")
end

---@param window     agent.gen.Window
---@param line_count integer
---@return string? nil when the whole file is shown
local function shown_part(window, line_count)
  if window.from == 0 and window.to == line_count - 1 then return nil end
  return ("Only lines %d-%d of the file's %d are shown, and blocks for this file can only go in those lines."):format(
    window.from + 1, window.to + 1, line_count)
end

---@param buf integer the current file's
---@return string? nil when no other file has any
local function unsaved_blocks(buf)
  local paths = vim.iter(hunks.all())
    :map(function (t) return t.hunk.buf end)
    :filter(function (b) return b ~= buf and vim.bo[b].modified end)
    :unique()
    :map(util.buf_name)
    :join(", ")
  if paths == "" then return nil end
  return ("Your earlier blocks in %s aren't saved, so Read and Grep show those files without them. What they define exists."):format(paths)
end

---@param request agent.gen.AskRequest | agent.gen.FixRequest | agent.gen.FollowUpRequest
---@param buf     integer the current file's
---@return string[]
local function earlier_turns(request, buf)
  if request.kind ~= "follow_up" then return {} end
  local out = {}
  for _, turn in ipairs(request.turns) do
    table.insert(out, "Earlier in this session the user asked: " .. turn.ask)
    table.insert(out, "You replied with these edit blocks:")
    table.insert(out, turn.reply)
  end
  table.insert(out, unsaved_blocks(buf))
  return out
end

---@param m agent.gen.Message
---@return string
function M.user_message(m)
  local parts = {
    "Project root: " .. m.cwd,
    ("Current file: %s (%s)"):format(util.buf_name(m.buf), vim.bo[m.buf].filetype),
    "<file>",
    file_text(m.buf, m.anchor, m.window, m.focus),
    "</file>"
  }
  table.insert(parts, shown_part(m.window, vim.api.nvim_buf_line_count(m.buf)))
  local cursor = cursor_line(m.buf, m.anchor, m.focus)
  if cursor then table.insert(parts, cursor) end
  local diags = m.request.kind ~= "fix" and diagnostics_near(m.buf, (target.rows(m.anchor))) or {}
  if #diags > 0 then
    table.insert(parts, "Diagnostics near the insertion point:")
    vim.list_extend(parts, diags)
  end
  if #m.hovers > 0 then
    table.insert(parts, "Language server hover info for symbols near the insertion point:")
    for _, h in ipairs(m.hovers) do
      table.insert(parts, "<hover>\n" .. h .. "\n</hover>")
    end
  end
  vim.list_extend(parts, earlier_turns(m.request, m.buf))
  if m.request.kind == "follow_up" and m.anchor.kind == "replace" then
    table.insert(parts, "The lines between <selection> and </selection> are the code this task reworks.")
  end
  table.insert(parts, "Task: " .. m.task)
  return table.concat(parts, "\n")
end

---@param request agent.gen.AskRequest | agent.gen.FixRequest | agent.gen.FollowUpRequest
---@return string?
function M.subject(request)
  local main = request.kind == "fix" and (request.diagnostics[1] or request.context[1])
  if not main then return nil end
  local text = "fix: " .. vim.split(main.message, "\n", { plain = true })[1]
  if vim.fn.strchars(text) <= SUBJECT_CHARS then return text end
  return vim.fn.strcharpart(text, 0, SUBJECT_CHARS - 1) .. "…"
end

return M
