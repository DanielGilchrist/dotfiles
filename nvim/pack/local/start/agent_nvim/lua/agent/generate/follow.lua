local moved = require("agent.generate.moved")
local timeline = require("agent.generate.timeline")

--- Where a reply's places in a buffer are, through any edit made while it
--- comes in. Lines go by the undo state. The rest are extmarks, since blocks
--- begin and end within lines, where only Neovim knows which side of them
--- something typed is on. It moves them all to one end when their rows are
--- replaced as a whole, so then they are put where their words went.
---@class agent.gen.Follow
---@field buf      integer
---@field ns       integer
---@field here     integer a mark that only goes with the buffer, when it is unloaded
---@field timeline agent.gen.Timeline<agent.gen.Places>
---@field known    agent.gen.Places when last looked at
---@field before   agent.gen.Marks before the edit being made
---@field taken    table<integer, true?> marks whose rows it replaced
---@field placed   table<integer, agent.gen.MarkAt?> where it put marks, as the next edit's text may be there already, too short for them
---@field left?    agent.gen.Left until it is known where an undo or redo went
---@field gone     table<integer, true> marks whose line was taken out
local M = {}
M.__index = M

---@class agent.gen.Places
---@field lines  agent.gen.Lines
---@field marks? agent.gen.Marks when the undo state was left

---@class agent.gen.Marks
---@field by   table<integer, vim.api.keyset.get_extmark_item>
---@field gone table<integer, true>

--- The buffer before an undo or redo.
---@class agent.gen.Left
---@field text  string[]
---@field lines agent.gen.Lines

---@param self agent.gen.Follow
---@return agent.gen.Marks
local function marks_now(self)
  local by = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(self.buf, self.ns, 0, -1, { details = true })) do by[m[1]] = m end
  return { by = by, gone = vim.deepcopy(self.gone) }
end

---@class agent.gen.MarkAt
---@field row      integer
---@field col      integer
---@field end_row? integer
---@field end_col? integer
---@field gone     boolean whether its line is

---@param m    vim.api.keyset.get_extmark_item
---@param gone boolean
---@return agent.gen.MarkAt
local function at(m, gone)
  local details = m[4] or {}
  return { row = m[2], col = m[3], end_row = details.end_row, end_col = details.end_col, gone = gone }
end

--- One over whole lines stays over them, the ones joined onto its last too.
--- One whose line is gone stays before the next one.
---@param by agent.gen.Moved
---@param p  agent.gen.MarkAt
---@return agent.gen.MarkAt
local function after(by, p)
  local row, col, gone = by:point(p.row, p.col)
  gone = gone or p.gone
  if not p.end_row then return { row = row, col = col, gone = gone } end
  if p.end_col == 0 and p.end_row > p.row then
    local first, stop = by:span(p.row, p.end_row)
    return { row = first or row, col = 0, end_row = stop or row, end_col = 0, gone = gone }
  end
  local end_row, end_col = by:point(p.end_row, p.end_col or 0)
  return { row = row, col = col, end_row = end_row, end_col = end_col, gone = gone }
end

---@param self agent.gen.Follow
---@param m    vim.api.keyset.get_extmark_item
---@param to   agent.gen.MarkAt
local function put(self, m, to)
  local id = m[1]
  if #vim.api.nvim_buf_get_extmark_by_id(self.buf, self.ns, id, {}) == 0 then return end
  local opts = vim.tbl_extend("force", m[4] or {}, { id = id, end_row = to.end_row, end_col = to.end_col, strict = false })
  opts.ns_id = nil
  self.gone[id], self.placed[id] = to.gone or nil, to
  vim.api.nvim_buf_set_extmark(self.buf, self.ns, to.row, to.col, opts)
end

---@param self agent.gen.Follow
---@param by   agent.gen.Moved
local function put_taken(self, by)
  for id, m in pairs(self.before.by) do
    if self.taken[id] then put(self, m, after(by, at(m, self.before.gone[id] == true))) end
  end
  self.taken = {}
end

--- Neovim puts marks back on an undo, but not on a redo.
---@param self  agent.gen.Follow
---@param marks agent.gen.Marks
local function put_back(self, marks)
  for id, m in pairs(marks.by) do
    put(self, m, at(m, marks.gone[id] == true))
    self.taken[id] = nil
  end
end

---@param left agent.gen.Left
---@param text string[] the buffer's now
---@return agent.gen.Moved
local function since(left, text)
  return moved.by({ first = 0, old = left.text, new = text, lined = false, whole = true })
end

---@param self agent.gen.Follow
---@return agent.gen.TimelineEvents<agent.gen.Places>
local function events(self)
  return {
    starts = function (text, undoing)
      if undoing and self.left then return end
      self.before, self.taken = marks_now(self), {}
      for id, m in pairs(self.before.by) do
        local to = self.placed[id]
        if to then
          m[2], m[3], self.taken[id] = to.row, to.col, true
          local details = m[4]
          if details then details.end_row, details.end_col = to.end_row, to.end_col end
        end
      end
      self.placed = {}
      self.known.marks = self.before
      if undoing then self.left = { text = vim.list_slice(text), lines = self.known.lines } end
    end,
    bytes = function (row, col, end_row, end_col)
      if end_row == row then return end
      local on = vim.api.nvim_buf_get_extmarks(self.buf, self.ns, { row, col }, { end_row, end_col }, { overlap = true })
      for _, m in ipairs(on) do self.taken[m[1]] = true end
    end,
    carry = function (was, edit)
      if edit.lined then
        self.known = { lines = was.lines }
        return self.known
      end
      local by = moved.by(edit)
      put_taken(self, by)
      self.known = { lines = by:lines(was.lines) }
      return self.known
    end,
    unseen = function (_, text)
      local left = self.left
      return { lines = left and since(left, text):lines(left.lines) or self.known.lines }
    end,
    jumped = function (held, text)
      local left = self.left
      self.known, self.left = held, nil
      if not left then return end
      if held.marks then put_back(self, held.marks) end
      if next(self.taken) then put_taken(self, since(left, text)) end
    end
  }
end

---@param buf  integer
---@param ns   integer the reply's
---@param rows table<integer, integer> 0-based, by line number as Claude saw it
---@return agent.gen.Follow
function M.start(buf, ns, rows)
  local lines = { first = rows, stop = vim.tbl_map(function (row) return row + 1 end, rows) } ---@type agent.gen.Lines
  local known = { lines = lines } ---@type agent.gen.Places
  local here = vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, {})
  local self = setmetatable({
    buf = buf, ns = ns, here = here, known = known, before = { by = {}, gone = {} }, taken = {}, placed = {}, gone = {}
  }, M)
  self.timeline = timeline.start(buf, known, events(self))
  return self
end

--- Neovim keeps marks at their rows when it reads the file again, but not when
--- the buffer was unloaded, after which nothing of the reply is there.
---@param self agent.gen.Follow
local function reread(self)
  local unloaded = #vim.api.nvim_buf_get_extmark_by_id(self.buf, self.ns, self.here, {}) == 0
  if unloaded then self.known = { lines = { first = {}, stop = {} } } end
  local left = { text = self.timeline.text, lines = self.known.lines } ---@type agent.gen.Left
  self.left = nil
  self.timeline = timeline.start(self.buf, self.known, events(self))
  local by = since(left, self.timeline.text)
  self.before = marks_now(self)
  for id in pairs(self.before.by) do self.taken[id] = true end
  put_taken(self, by)
  self.known = { lines = by:lines(left.lines) }
  local state = self.timeline:state()
  state.held = self.known
end

--- Puts its marks right after an edit, before they are read.
---@return agent.gen.Lines
function M:look()
  if not vim.api.nvim_buf_is_loaded(self.buf) then return self.known.lines end
  if self.timeline.stopped then reread(self) end
  local lines = self.timeline:state().held.lines
  self.placed = {}
  return lines
end

---@param id integer
---@return boolean whether the line a mark was on is gone, and it is now before the next one
function M:lost(id)
  return self.gone[id] == true
end

function M:stop()
  self.timeline:stop()
end

return M
