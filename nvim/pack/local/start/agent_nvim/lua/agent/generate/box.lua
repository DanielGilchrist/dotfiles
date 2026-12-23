require("agent.generate.highlights")

--- The prompt for an ask: a bordered float laid over blank virtual lines
--- under the target, so it pushes the code down instead of covering it.
---@class AgentGenerateBox
local M = {}

M.GAP_NS = vim.api.nvim_create_namespace("agent_generate_box_gap")
local MAX_HEIGHT = 8
local MAX_RECENT = 50
local MAX_WIDTH = 80
local MIN_WIDTH = 40
local BORDER = 2
local RELAYOUT_OPTIONS = { "number", "relativenumber", "signcolumn", "foldcolumn", "statuscolumn" }

---@alias agent.gen.BoxAction "send" | "newline" | "cancel" | "older" | "newer"

---@class agent.gen.BoxKey
---@field modes  string | string[]
---@field lhs    string
---@field action agent.gen.BoxAction
---@field hint?  string shown in the box's footer

---@type agent.gen.BoxKey[]
local KEYS = {
  { modes = { "i", "n" }, lhs = "<CR>", action = "send", hint = "⏎ send" },
  { modes = "i", lhs = "<S-CR>", action = "newline", hint = "⇧⏎ newline" },
  { modes = "i", lhs = "<C-j>", action = "newline" },
  { modes = "n", lhs = "<Esc>", action = "cancel", hint = "⎋⎋ cancel" },
  { modes = "n", lhs = "q", action = "cancel" },
  { modes = { "i", "n" }, lhs = "<C-c>", action = "cancel" },
  { modes = { "i", "n" }, lhs = "<Up>", action = "older" },
  { modes = { "i", "n" }, lhs = "<Down>", action = "newer" }
}

--- Neovim cuts a footer too wide for the border from the left, which
--- would drop "send" first, so hints are dropped from the end instead.
---@param width integer the float's width inside the border
---@return string
local function footer(width)
  local hints = {}
  for _, key in ipairs(KEYS) do
    if key.hint then table.insert(hints, key.hint) end
  end
  while #hints > 0 do
    local text = " " .. table.concat(hints, " · ") .. " "
    if vim.api.nvim_strwidth(text) <= width then return text end
    table.remove(hints)
  end
  return ""
end

---@type string[] earlier asks, most recent first
local recent_asks = {}

--- `recalled` shows `recent_asks[index]`, and `draft` is what was typed
--- before the first recall, which going past the most recent brings back.
---@alias agent.gen.Recall
---| { kind: "draft" }
---| { kind: "recalled", index: integer, draft: string[] }

---@alias agent.gen.BoxFit
---| { kind: "shown", row: integer, height: integer }
---| { kind: "hidden" }

---@class agent.gen.BoxOrigin
---@field win    integer
---@field buf    integer
---@field cursor [integer, integer]

---@class agent.gen.BoxSpan
---@field col   integer from the origin window's left
---@field width integer of the float's text, inside the border

--- A box is open exactly while it is `open_box`.
---@class agent.gen.Box
---@field origin  agent.gen.BoxOrigin
---@field win     integer the float
---@field buf     integer
---@field gap     integer extmark id in GAP_NS on the origin buffer, holding the blank lines
---@field scoped  boolean whether the gap shows in the origin window only
---@field group   integer
---@field recall  agent.gen.Recall
---@field on_done fun(text: string?)
local Box = {}
Box.__index = Box

---@class agent.gen.BoxOpts
---@field win   integer
---@field buf   integer
---@field row   integer 0-based, the row the box opens under
---@field label string

---@type agent.gen.Box?
local open_box

---@param text string
local function remember(text)
  for i = #recent_asks, 1, -1 do
    if recent_asks[i] == text then table.remove(recent_asks, i) end
  end
  table.insert(recent_asks, 1, text)
  while #recent_asks > MAX_RECENT do table.remove(recent_asks) end
end

---@param buf integer
---@return string[]
local function lines_of(buf)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

---@param box agent.gen.Box
---@return string? nil when nothing but blanks was typed
local function typed(box)
  local text = vim.trim(table.concat(lines_of(box.buf), "\n"))
  return text ~= "" and text or nil
end

---@param buf    integer
---@param row    integer
---@param rows   integer
---@param scoped boolean
---@param id?    integer the gap to resize
---@return integer
local function set_gap(buf, row, rows, scoped, id)
  local blank = {}
  for i = 1, rows do blank[i] = { { "", "" } } end
  return vim.api.nvim_buf_set_extmark(buf, M.GAP_NS, row, 0, { id = id, virt_lines = blank, scoped = scoped or nil })
end

--- Another window on the same buffer would show the gap as a hole in its code.
---@param win integer
---@return boolean scoped false where the experimental API is missing
local function scope_gap(win)
  return (pcall(vim.api.nvim__ns_set, M.GAP_NS, { wins = { win } }))
end

---@param box agent.gen.Box
---@return integer? row nil once the origin buffer is gone
local function gap_row(box)
  if not vim.api.nvim_buf_is_valid(box.origin.buf) then return nil end
  return vim.api.nvim_buf_get_extmark_by_id(box.origin.buf, M.GAP_NS, box.gap, {})[1]
end

---@param box agent.gen.Box
---@return integer
local function text_rows(box)
  return vim.api.nvim_win_text_height(box.win, {}).all
end

---@param box agent.gen.Box
---@return integer
local function wanted_height(box)
  return math.max(1, math.min(MAX_HEIGHT, text_rows(box)))
end

--- A closed fold would hide the gap, and the float would cover the lines after it.
---@param win integer
---@param row integer
local function unfold(win, row)
  vim.api.nvim_win_call(win, function ()
    if vim.fn.foldclosed(row + 1) ~= -1 then vim.cmd(("%dfoldopen!"):format(row + 1)) end
  end)
end

--- From the anchor's indent, kept wide enough to type in.
---@param win integer
---@param row integer
---@return agent.gen.BoxSpan
local function span(win, row)
  local info = assert(vim.fn.getwininfo(win)[1])
  local text_width = info.width - info.textoff
  local indent = vim.api.nvim_win_call(win, function ()
    return vim.fn.indent(row + 1) - vim.fn.winsaveview().leftcol
  end)
  indent = math.max(0, indent)
  local outer = math.max(math.min(MAX_WIDTH, text_width - indent), math.min(MIN_WIDTH, text_width))
  return {
    col = info.textoff + math.max(0, math.min(indent, text_width - outer)),
    width = math.max(1, outer - BORDER)
  }
end

--- The window row under the anchor's last screen row, nil while the anchor
--- is above the window.
---@param win integer
---@param row integer
---@return integer?
local function row_below(win, row)
  ---@type vim.fn.winsaveview.ret
  local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  local top = view.topline - 1
  if row < top then return nil end
  local rows = vim.api.nvim_win_text_height(win, { start_row = top, start_vcol = view.skipcol, end_row = row }).all
  return view.topfill + rows
end

--- The float is kept inside the origin window: a gap scrolled off either
--- edge would otherwise put it over the lines next to it.
---@param win    integer
---@param row    integer
---@param height integer
---@return agent.gen.BoxFit
local function fit(win, row, height)
  local below = row_below(win, row)
  if not below then return { kind = "hidden" } end
  local shown = math.min(height, vim.api.nvim_win_get_height(win) - below - BORDER)
  if shown < 1 then return { kind = "hidden" } end
  return { kind = "shown", row = below, height = shown }
end

--- Scrolls the origin the least that shows the anchor with the whole box
--- under it, when it opens, grows, or is typed in while scrolled away.
---@param win  integer
---@param row  integer
---@param rows integer the box's, border included
local function reveal(win, row, rows)
  local limit = vim.api.nvim_win_get_height(win)
  ---@param top integer
  ---@return boolean
  local function fits(top)
    return vim.api.nvim_win_text_height(win, { start_row = top, end_row = row }).all + rows <= limit
  end
  local top = vim.fn.line("w0", win) - 1
  if row >= top and fits(top) then return end
  local lo, hi = math.min(top, row), row
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if fits(mid) then hi = mid else lo = mid + 1 end
  end
  vim.api.nvim_win_call(win, function () vim.fn.winrestview({ topline = lo + 1, topfill = 0, skipcol = 0 }) end)
end

--- Text wraps at the float's width, so the width is set before the height is measured.
---@param box   agent.gen.Box
---@param width integer
local function fit_width(box, width)
  if vim.api.nvim_win_get_width(box.win) == width then return end
  vim.api.nvim_win_set_config(box.win, {
    width = width,
    footer = { { footer(width), "AgentGenerateHint" } },
    footer_pos = "right"
  })
end

---@param box    agent.gen.Box
---@param row    integer
---@param height integer
local function size_gap(box, row, height)
  set_gap(box.origin.buf, row, height + BORDER, box.scoped, box.gap)
end

---@param box    agent.gen.Box
---@param row    integer
---@param col    integer
---@param height integer
local function place_float(box, row, col, height)
  local shown = fit(box.origin.win, row, height)
  vim.api.nvim_win_set_config(box.win, {
    relative = "win",
    win = box.origin.win,
    row = shown.kind == "shown" and shown.row or 0,
    col = col,
    height = shown.kind == "shown" and shown.height or height,
    hide = shown.kind == "hidden"
  })
end

--- A float that shrinks keeps the topline it scrolled to while it was
--- taller, which would hide its first lines with room left to show them.
---@param box agent.gen.Box
local function show_from_top(box)
  if text_rows(box) <= vim.api.nvim_win_get_height(box.win) then
    vim.api.nvim_win_call(box.win, function () vim.fn.winrestview({ topline = 1 }) end)
  end
end

---@param box    agent.gen.Box
---@param scroll boolean whether the origin window may scroll to show the box
local function layout(box, scroll)
  local win, row = box.origin.win, gap_row(box)
  if not (row and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_is_valid(box.win)) then return end
  unfold(win, row)
  local at = span(win, row)
  fit_width(box, at.width)
  local height = wanted_height(box)
  size_gap(box, row, height)
  if scroll then reveal(win, row, height + BORDER) end
  place_float(box, row, at.col, height)
  show_from_top(box)
end

---@param o agent.gen.BoxOrigin
---@return boolean
local function origin_shown(o)
  return vim.api.nvim_win_is_valid(o.win) and vim.api.nvim_win_get_buf(o.win) == o.buf
end

---@param o agent.gen.BoxOrigin
local function restore_cursor(o)
  if not origin_shown(o) then return end
  local last = vim.api.nvim_buf_line_count(o.buf)
  vim.api.nvim_win_set_cursor(o.win, { math.min(o.cursor[1], last), o.cursor[2] })
end

--- Insert mode can outlive the box when it was left with the mouse, and
--- ending it moves the cursor one left once this returns, so the cursor is
--- put back again after that.
---@param o agent.gen.BoxOrigin
local function restore_focus(o)
  local inserting = vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
  vim.cmd.stopinsert()
  if not origin_shown(o) then return end
  vim.api.nvim_set_current_win(o.win)
  restore_cursor(o)
  if inserting then vim.schedule(function () restore_cursor(o) end) end
end

---@param box  agent.gen.Box
---@param text string?
local function close(box, text)
  if open_box ~= box then return end
  open_box = nil
  vim.api.nvim_del_augroup_by_id(box.group)
  if vim.api.nvim_buf_is_valid(box.origin.buf) then vim.api.nvim_buf_del_extmark(box.origin.buf, M.GAP_NS, box.gap) end
  restore_focus(box.origin)
  if vim.api.nvim_win_is_valid(box.win) then vim.api.nvim_win_close(box.win, true) end
  box.on_done(text)
end

function Box:submit()
  if open_box ~= self then return end
  local text = typed(self)
  if text then remember(text) end
  close(self, text)
end

function Box:cancel()
  close(self, nil)
end

--- For a job that ended while the box asked: what was typed is kept in the
--- recent asks. Closing waits, as the job may end inside an autocmd.
---@return string? typed
function Box:abandon()
  if open_box ~= self then return nil end
  local text = typed(self)
  if text then remember(text) end
  vim.schedule(function () self:cancel() end)
  return text
end

---@param box   agent.gen.Box
---@param lines string[]
---@param at    "first" | "last" the line the cursor ends on, at its end
local function show(box, lines, at)
  vim.api.nvim_buf_set_lines(box.buf, 0, -1, false, lines)
  local row = at == "first" and 1 or #lines
  vim.api.nvim_win_set_cursor(box.win, { row, #lines[row] })
  layout(box, true)
end

---@param box agent.gen.Box
---@return integer 0 for the draft
local function recall_index(box)
  return box.recall.kind == "recalled" and box.recall.index or 0
end

---@param box   agent.gen.Box
---@param index integer 0 for the draft
---@param at    "first" | "last"
local function recall(box, index, at)
  local draft = box.recall.kind == "recalled" and box.recall.draft or lines_of(box.buf)
  local ask = recent_asks[index]
  if ask then
    box.recall = { kind = "recalled", index = index, draft = draft }
    show(box, vim.split(ask, "\n", { plain = true }), at)
  else
    box.recall = { kind = "draft" }
    show(box, draft, at)
  end
end

--- Whether the cursor has a screen row to move to, so a wrapped line is
--- walked row by row before the arrows recall.
---@param box  agent.gen.Box
---@param step 1 | -1 1 for up
---@return boolean
local function can_move(box, step)
  local lnum, col = unpack(vim.api.nvim_win_get_cursor(box.win))
  local vcol = vim.api.nvim_win_call(box.win, function () return vim.fn.virtcol({ lnum, col + 1 }, true)[1] end)
  local row = vim.api.nvim_win_text_height(box.win, { start_row = 0, end_row = lnum - 1, end_vcol = vcol }).all
  if step == 1 then return row > 1 end
  return row < text_rows(box)
end

--- Older asks from the first screen row, newer ones from the last;
--- anywhere else the arrow moves the cursor a screen row.
---@param step 1 | -1 1 for older
function Box:cycle(step)
  if open_box ~= self then return end
  if can_move(self, step) then
    vim.api.nvim_win_call(self.win, function () vim.cmd.normal({ step == 1 and "gk" or "gj", bang = true }) end)
    return
  end
  local index = recall_index(self) + step
  if index < 0 or index > #recent_asks then return end
  recall(self, index, step == 1 and "first" or "last")
end

--- Leaving insert mode takes effect after the mapping returns, so closing
--- waits for it: the origin cursor would otherwise be moved one left.
---@param fn fun()
---@return fun()
local function after_insert(fn)
  return function ()
    vim.cmd.stopinsert()
    vim.schedule(fn)
  end
end

--- <CR> picks the completion while blink.cmp's menu shows, as its `enter` preset does elsewhere.
---@return boolean
local function completion_accepted()
  local ok, blink = pcall(function () return require("blink.cmp") end)
  return ok and blink.is_visible() and blink.accept() or false
end

---@param box agent.gen.Box
---@return table<agent.gen.BoxAction, string | fun()>
local function actions(box)
  local submit = after_insert(function () box:submit() end)
  return {
    send = function ()
      if not completion_accepted() then submit() end
    end,
    newline = "<CR>",
    cancel = after_insert(function () box:cancel() end),
    older = function () box:cycle(1) end,
    newer = function () box:cycle(-1) end
  }
end

---@param box agent.gen.Box
local function map_keys(box)
  local rhs = actions(box)
  for _, key in ipairs(KEYS) do
    vim.keymap.set(key.modes, key.lhs, rhs[key.action], { buffer = box.buf, nowait = true })
  end
end

--- Closing from an autocmd is deferred: windows can't be closed in some of them.
---@param box agent.gen.Box
local function watch(box)
  local group = box.group
  local function cancel() vim.schedule(function () box:cancel() end) end
  local function relayout() layout(box, false) end
  ---@param events vim.api.keyset.events | vim.api.keyset.events[]
  ---@param opts   vim.api.keyset.create_autocmd
  local function on(events, opts)
    vim.api.nvim_create_autocmd(events, vim.tbl_extend("error", { group = group }, opts))
  end
  on("WinLeave", { buffer = box.buf, callback = cancel })
  on("BufUnload", { buffer = box.origin.buf, callback = cancel })
  on("WinClosed", { pattern = { tostring(box.origin.win), tostring(box.win) }, callback = cancel })
  on({ "TextChanged", "TextChangedI", "TextChangedP" }, { buffer = box.buf, callback = function () layout(box, true) end })
  on({ "CursorMoved", "CursorMovedI" }, { buffer = box.buf, callback = relayout })
  on({ "WinResized", "VimResized" }, { callback = relayout })
  on("WinScrolled", { pattern = tostring(box.origin.win), callback = relayout })
  on("OptionSet", { pattern = RELAYOUT_OPTIONS, callback = relayout })
  vim.api.nvim_buf_attach(box.origin.buf, false, {
    on_lines = function ()
      if open_box ~= box then return true end
      vim.schedule(relayout)
    end
  })
end

---@return integer
local function scratch()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  return buf
end

---@param opts agent.gen.BoxOpts
---@param buf  integer
---@return integer
local function open_float(opts, buf)
  local at = span(opts.win, opts.row)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win",
    win = opts.win,
    row = row_below(opts.win, opts.row) or 0,
    col = at.col,
    width = at.width,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = { { " " .. opts.label .. " ", "AgentGeneratePromptBorder" } },
    title_pos = "left",
    footer = { { footer(at.width), "AgentGenerateHint" } },
    footer_pos = "right"
  })
  vim.wo[win].winhighlight = "NormalFloat:AgentGeneratePrompt,FloatBorder:AgentGeneratePromptBorder,FoldColumn:AgentGeneratePrompt"
  vim.wo[win].foldcolumn = "1"
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  return win
end

--- Opens the box under `opts.row` and calls `on_done` once with what was
--- sent, or nil when it was cancelled, left or sent empty. Only one box is
--- open at a time: callers refuse to ask while one is.
---@param opts    agent.gen.BoxOpts
---@param on_done fun(text: string?)
---@return agent.gen.Box
function M.ask(opts, on_done)
  assert(not open_box, "agent: a prompt box is already open")
  unfold(opts.win, opts.row)
  local scoped = scope_gap(opts.win)
  local buf = scratch()
  ---@type agent.gen.Box
  local box = setmetatable({
    origin = { win = opts.win, buf = opts.buf, cursor = vim.api.nvim_win_get_cursor(opts.win) },
    gap = set_gap(opts.buf, opts.row, 1 + BORDER, scoped),
    scoped = scoped,
    buf = buf,
    win = open_float(opts, buf),
    group = vim.api.nvim_create_augroup("agent_generate_box", {}),
    recall = { kind = "draft" },
    on_done = on_done
  }, Box)
  open_box = box
  map_keys(box)
  layout(box, true)
  watch(box)
  vim.cmd.startinsert()
  return box
end

---@return agent.gen.Box? the open box
function M.current()
  return open_box
end

return M
