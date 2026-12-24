--- Where hunks are at each undo state of a buffer. Extmarks can't tell: undo
--- puts them back, a redo doesn't, and replaced text collapses them.
---@class agent.gen.Timeline
---@field buf      integer
---@field text     string[] the buffer's lines
---@field states   table<integer, agent.gen.State> by undo state, as they were when it was left
---@field seq?     integer the undo state `text` is at, nil after an undo or redo until the next look
---@field edit     agent.gen.Still | agent.gen.Editing | agent.gen.Undoing
---@field prune_at integer the undo state to drop unreachable ones at
---@field stopped  boolean
---@field on       agent.gen.TimelineEvents
local M = {}
M.__index = M

--- Fewest undo states between looking for unreachable ones, as that walks the
--- whole undo tree.
local PRUNE_EVERY = 100

---@class agent.gen.State
---@field held   agent.gen.Held[]
---@field after? integer the state it was made from, nil when that wasn't seen

--- A hunk by how far it is below the one before it, so that undo states share
--- those an edit only moved. Never changed in place.
---@class agent.gen.Held
---@field hunk   agent.gen.Hunk
---@field before agent.gen.Part[]
---@field notes  string[]
---@field above  integer rows between the two
---@field rows   integer

--- Rows `first` to `stop` (exclusive) that a hunk holds, 0-based. Equal when
--- it only removed lines, from between rows `first - 1` and `first`.
---@class agent.gen.HunkSpan
---@field hunk   agent.gen.Hunk
---@field first  integer
---@field stop   integer
---@field before agent.gen.Part[] what the rows held before it
---@field notes  string[] why, from the headers of its block and the hunks it took in

---@class agent.gen.TimelineEvents
---@field carry  fun(spans: agent.gen.HunkSpan[], first: integer, old: string[], new: string[], lined: boolean): agent.gen.HunkSpan[] where they are once `new` replaced the lines `old` from row `first`, each at its row when `lined`
---@field jumped fun() an undo or redo moved to another state, or states went out of the undo tree

---@class agent.gen.Still
---@field kind "still"

--- Undo and redo change the lines first, with nothing left to write in the
--- undo tree, then report the bytes, then end in a tick. The state they reach
--- is only known after that.
---@class agent.gen.Undoing
---@field kind "undoing"

--- A command may change lines in several steps, such as a filter, which adds
--- its output before it deletes its input. It is one edit until the next undo
--- state, a look at this one, or an undo.
---@class agent.gen.Editing
---@field kind  "editing"
---@field seq   integer the undo state it makes
---@field lined boolean whether every line is still at its row, as the bytes only changed inside lines
---@field rows? agent.gen.EditedRows nil until the first of them

--- Rows `first` to `stop` (exclusive) held the lines `old` before the edit.
--- Changed in place.
---@class agent.gen.EditedRows
---@field first integer
---@field stop  integer
---@field old   string[]

---@type agent.gen.Still
local STILL = { kind = "still" }
---@type agent.gen.Undoing
local UNDOING = { kind = "undoing" }

---@param spans agent.gen.HunkSpan[]
---@param like  agent.gen.Held[] of another state, to share those that are the same
---@return agent.gen.Held[]
local function relative(spans, like)
  local out, row = {}, 0
  for i, t in ipairs(spans) do
    local above, rows, k = t.first - row, t.stop - t.first, like[i]
    local same = k and k.hunk == t.hunk and k.before == t.before and k.notes == t.notes and k.above == above and k.rows == rows
    out[i] = same and k or { hunk = t.hunk, before = t.before, notes = t.notes, above = above, rows = rows }
    row = t.stop
  end
  return out
end

---@param held agent.gen.Held[]
---@return agent.gen.HunkSpan[]
local function absolute(held)
  local out, row = {}, 0
  for i, k in ipairs(held) do
    local first = row + k.above
    row = first + k.rows
    out[i] = { hunk = k.hunk, before = k.before, notes = k.notes, first = first, stop = row }
  end
  return out
end

---@param list  string[] changed in place
---@param first integer 0-based
---@param stop  integer exclusive
---@param new   string[]
local function splice(list, first, stop, new)
  local count, by = #list, #new - (stop - first)
  if by > 0 then
    for i = count, stop + 1, -1 do list[i + by] = list[i] end
  elseif by < 0 then
    for i = stop + 1, count - by do list[i + by] = list[i] end
  end
  for i, line in ipairs(new) do list[first + i] = line end
end

---@generic T
---@param buf integer
---@param fn  fun(): T
---@return T
local function within(buf, fn)
  if vim.api.nvim_get_current_buf() == buf then return fn() end
  return vim.api.nvim_buf_call(buf, fn)
end

---@param buf integer
---@return integer
local function change_number(buf)
  return within(buf, vim.fn.changenr)
end

--- `:undojoin` is refused from an undo or redo until the next edit (E790),
--- and does nothing in the middle of an edit. undotree() would tell as well,
--- at a cost that grows with the undo tree.
--- Under `:silent!` only v:errmsg has the refusal.
---@param buf integer
---@return boolean
local function is_undoing(buf)
  local errmsg = vim.v.errmsg
  vim.v.errmsg = ""
  local ok = within(buf, function () return (pcall(vim.cmd.undojoin)) end)
  local refused = not ok or vim.v.errmsg ~= ""
  vim.v.errmsg = errmsg
  return refused
end

---@param buf integer
---@return table<integer, integer> parent the state each undo state follows, 0 for the oldest there is
local function undo_parents(buf)
  local parent = {}
  ---@param entries vim.fn.undotree.entry[]
  ---@param above   integer
  local function walk(entries, above)
    for _, e in ipairs(entries) do
      parent[e.seq] = above
      if e.alt then walk(e.alt, above) end
      above = e.seq
    end
  end
  walk(vim.fn.undotree(buf).entries, 0)
  return parent
end

--- Past `undolevels` the oldest states go, and what was the state before
--- those left is now state 0.
---@param self   agent.gen.Timeline
---@param parent table<integer, integer>
---@return integer count of states in the undo tree
local function prune(self, parent)
  local kept, count = { [0] = self.states[0] }, 0
  for seq, above in pairs(parent) do
    local state = self.states[seq]
    kept[seq], count = state, count + 1
    if above == 0 and state and state.after then kept[0] = self.states[state.after] or kept[0] end
  end
  self.states = kept
  return count
end

--- A state not seen yet starts with what the nearest one before it had.
---@param self agent.gen.Timeline
---@param now  integer the undo state the buffer is at
---@return agent.gen.State
local function arrive(self, now)
  if self.seq then return self.states[self.seq] end
  if now == 0 or not self.states[now] then
    local parent = undo_parents(self.buf)
    prune(self, parent)
    local seq = now ---@type integer?
    while seq and not self.states[seq] do seq = parent[seq] end
    self.states[now] = self.states[now] or { held = seq and self.states[seq].held or {}, after = parent[now] }
  end
  self.seq = now
  self.on.jumped()
  return self.states[now]
end

--- A buffer that lost all its lines still shows an empty row. To a hunk that
--- held some of them, that is no line put in their place.
---@param self  agent.gen.Timeline
---@param rows  agent.gen.EditedRows
---@param spans agent.gen.HunkSpan[] before the edit
---@return string[]
local function lines_now(self, rows, spans)
  local count = #rows.old
  local emptied = #self.text == 1 and self.text[1] == "" and count > 1
  local partly = emptied and vim.iter(spans):any(function (t)
    return t.first < count and t.stop > 0 and t.stop - t.first < count
  end)
  return partly and {} or vim.list_slice(self.text, rows.first + 1, rows.stop)
end

---@param self agent.gen.Timeline
local function settle(self)
  local e = self.edit
  if e.kind ~= "editing" or not e.rows then return end
  local rows = e.rows
  self.edit = STILL
  local state = arrive(self, self.seq or e.seq)
  local was = absolute(state.held)
  local new = lines_now(self, rows, was)
  local held = relative(self.on.carry(was, rows.first, rows.old, new, e.lined and #rows.old == #new), state.held)
  if self.seq == e.seq then
    state.held = held
  else
    self.states[e.seq] = { held = held, after = self.seq }
    self.seq = e.seq
  end
  if e.seq < self.prune_at then return end
  self.prune_at = e.seq + math.max(PRUNE_EVERY, prune(self, undo_parents(self.buf)))
  self.on.jumped()
end

---@param self agent.gen.Timeline
---@return agent.gen.Editing the edit under way, or a new one in a new undo state
local function editing(self)
  local seq = change_number(self.buf)
  local e = self.edit
  if e.kind == "editing" and e.seq == seq then return e end
  settle(self)
  local new = { kind = "editing", seq = seq, lined = true } ---@type agent.gen.Editing
  self.edit = new
  return new
end

--- Adds rows `first` to `stop` to the edited ones.
---@param rows  agent.gen.EditedRows
---@param text  string[] before the change
---@param first integer
---@param stop  integer
local function widen(rows, text, first, stop)
  if first < rows.first then
    rows.old = vim.list_extend(vim.list_slice(text, first + 1, rows.first), rows.old)
    rows.first = first
  end
  if stop > rows.stop then
    vim.list_extend(rows.old, text, rows.stop + 1, stop)
    rows.stop = stop
  end
end

--- Emptying a buffer is reported as no lines left when it has one, so a count
--- that doesn't add up compares all of them. What comes after that goes into
--- a buffer without lines, so it is another edit.
---@param self  agent.gen.Timeline
---@param first integer
---@param stop  integer
---@param new_stop integer
local function changed(self, first, stop, new_stop)
  local count = vim.api.nvim_buf_line_count(self.buf)
  local emptied = #self.text - stop + new_stop ~= count
  if emptied then first, stop, new_stop = 0, #self.text, count end
  local new = vim.api.nvim_buf_get_lines(self.buf, first, new_stop, false)
  if self.edit.kind ~= "undoing" and is_undoing(self.buf) then
    settle(self)
    self.edit = UNDOING
  end
  if self.edit.kind == "undoing" then
    splice(self.text, first, stop, new)
    return
  end
  local e = editing(self)
  local rows = e.rows or { first = first, stop = first, old = {} } ---@type agent.gen.EditedRows
  widen(rows, self.text, first, stop)
  rows.stop = rows.stop + #new - (stop - first)
  e.rows = rows
  splice(self.text, first, stop, new)
  if emptied then settle(self) end
end

---@param buf integer
---@param on  agent.gen.TimelineEvents
---@return agent.gen.Timeline
function M.start(buf, on)
  local seq = change_number(buf)
  ---@type agent.gen.Timeline
  local self = setmetatable({
    buf = buf,
    text = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    states = { [seq] = { held = {} } },
    seq = seq,
    edit = STILL,
    prune_at = seq + PRUNE_EVERY,
    stopped = false,
    on = on
  }, M)
  vim.api.nvim_buf_attach(buf, false, {
    on_bytes = function (_, _, _, _, _, _, old_rows, _, _, new_rows)
      if self.edit.kind == "undoing" then return end
      local e = editing(self)
      e.lined = e.lined and old_rows == 0 and new_rows == 0
    end,
    on_lines = function (_, _, _, first, stop, new_stop)
      if self.stopped then return true end
      changed(self, first, stop, new_stop)
    end,
    on_changedtick = function ()
      settle(self)
      self.edit, self.seq = STILL, nil
    end,
    -- Without one, undoing past a reload of the file detaches.
    on_reload = function () end
  })
  return self
end

function M:stop()
  self.stopped = true
end

---@return agent.gen.State the one the buffer is at, the same table each time it is there
function M:state()
  settle(self)
  return arrive(self, self.seq or change_number(self.buf))
end

---@return agent.gen.HunkSpan[] by position
function M:spans()
  return absolute(self:state().held)
end

---@param fits fun(hunk: agent.gen.Hunk, before: agent.gen.Part[], rows: integer): boolean
---@return boolean whether any undo state has a hunk that fits
function M:any(fits)
  for _, state in pairs(self.states) do
    for _, k in ipairs(state.held) do
      if fits(k.hunk, k.before, k.rows) then return true end
    end
  end
  return false
end

---@param spans  agent.gen.HunkSpan[]
---@param state? agent.gen.State another one than the current one
function M:set(spans, state)
  state = state or self:state()
  state.held = relative(spans, state.held)
end

return M
