--- Where things are at each undo state of a buffer, by row: hunks, or the
--- lines a reply names. Extmarks can't tell: undo puts them back, a redo
--- doesn't, and replaced text collapses them. `T` holds where they are.
---@class agent.gen.Timeline<T>
---@field buf      integer
---@field text     string[] the buffer's lines
---@field states   table<integer, agent.gen.State<T>> by undo state, as they were when it was left
---@field seq?     integer the undo state `text` is at, nil after an undo or redo until the next look
---@field edit     agent.gen.Still | agent.gen.Editing | agent.gen.Undoing
---@field prune_at integer the undo state to drop unreachable ones at
---@field stopped  boolean by `stop`, or as the buffer was unloaded or its file read again
---@field on       agent.gen.TimelineEvents<T>
local M = {}
M.__index = M

--- Fewest undo states between looking for unreachable ones, as that walks the
--- whole undo tree.
local PRUNE_EVERY = 100

---@class agent.gen.State<T>
---@field held   T
---@field after? integer the state it was made from, nil when that wasn't seen

--- Lines `new` replaced the lines `old` from row `first`.
---@class agent.gen.Edit
---@field first integer
---@field old   string[]
---@field new   string[]
---@field lined boolean whether each is at its row, as the bytes only changed inside lines
---@field whole boolean whether `new` is all the buffer has
---@field swapped? integer how many of the first lines went below the rest, as `:move` does to either

---@class agent.gen.TimelineEvents<T>
---@field starts? fun(text: string[], undoing: boolean) an edit, or an undo or redo, is about to move extmarks and `text`
---@field bytes?  fun(row: integer, col: integer, end_row: integer, end_col: integer) a step of it is about to move them, replacing the text between the two
---@field carry   fun(was: T, edit: agent.gen.Edit): T where they are after the edit
---@field unseen  fun(near: T?, text: string[]): T where they are at a state undo reached that wasn't seen before, `near` at the closest one it follows
---@field jumped  fun(held: T, text: string[]) they may be anywhere now: undo or redo reached a state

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
---@field move  agent.gen.Unmoved | agent.gen.Copied | agent.gen.Swapped how far it is a `:move`

---@class agent.gen.Unmoved
---@field kind "none"

--- Its first step, which puts the lines in where they go.
---@class agent.gen.Copied
---@field kind  "copied"
---@field first integer
---@field lines string[]

--- Its last, which takes them out where they were.
---@class agent.gen.Swapped
---@field kind  "swapped"
---@field count integer as in `agent.gen.Edit`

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
---@type agent.gen.Unmoved
local UNMOVED = { kind = "none" }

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

---@param e     agent.gen.Editing before the step
---@param text  string[] before it
---@param first integer
---@param stop  integer
---@param new   string[]
---@return agent.gen.Unmoved | agent.gen.Copied | agent.gen.Swapped
local function move_after(e, text, first, stop, new)
  local move = e.move
  if not e.rows and first == stop then return { kind = "copied", first = first, lines = new } end
  if move.kind ~= "copied" or #new > 0 then return UNMOVED end
  local to, count = move.first, #move.lines
  if not vim.deep_equal(vim.list_slice(text, first + 1, stop), move.lines) then return UNMOVED end
  if stop <= to then return { kind = "swapped", count = count } end
  return first >= to + count and { kind = "swapped", count = first - count - to } or UNMOVED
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
---@param self   agent.gen.Timeline<any>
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
---@generic T
---@param self agent.gen.Timeline<T>
---@param now  integer the undo state the buffer is at
---@return agent.gen.State<T>
local function arrive(self, now)
  if self.seq then return self.states[self.seq] end
  if now == 0 or not self.states[now] then
    local parent = undo_parents(self.buf)
    prune(self, parent)
    local seq = now ---@type integer?
    while seq and not self.states[seq] do seq = parent[seq] end
    self.states[now] = self.states[now] or { held = self.on.unseen(seq and self.states[seq].held, self.text), after = parent[now] }
  end
  self.seq = now
  self.on.jumped(self.states[now].held, self.text)
  return self.states[now]
end

---@generic T
---@param self agent.gen.Timeline<T>
local function settle(self)
  local e = self.edit
  if e.kind ~= "editing" or not e.rows then return end
  local rows = e.rows
  self.edit = STILL
  local state = arrive(self, self.seq or e.seq)
  local new = vim.list_slice(self.text, rows.first + 1, rows.stop)
  local held = self.on.carry(state.held, {
    first = rows.first,
    old = rows.old,
    new = new,
    lined = e.lined and #rows.old == #new,
    whole = #new == #self.text,
    swapped = e.move.kind == "swapped" and e.move.count or nil
  })
  if self.seq == e.seq then
    state.held = held
  else
    self.states[e.seq] = { held = held, after = self.seq }
    self.seq = e.seq
  end
  if e.seq < self.prune_at then return end
  self.prune_at = e.seq + math.max(PRUNE_EVERY, prune(self, undo_parents(self.buf)))
  self.on.jumped(held, self.text)
end

---@param self agent.gen.Timeline<any>
---@return agent.gen.Editing the edit under way, or a new one in a new undo state
local function editing(self)
  local seq = change_number(self.buf)
  local e = self.edit
  if e.kind == "editing" and e.seq == seq then return e end
  settle(self)
  if not self.seq then arrive(self, self.states[seq] and seq or undo_parents(self.buf)[seq] or seq) end
  if self.on.starts then self.on.starts(self.text, false) end
  local new = { kind = "editing", seq = seq, lined = true, move = UNMOVED } ---@type agent.gen.Editing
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
--- that doesn't add up compares all of them.
---@param self  agent.gen.Timeline<any>
---@param first integer
---@param stop  integer
---@param new_stop integer
local function changed(self, first, stop, new_stop)
  local count = vim.api.nvim_buf_line_count(self.buf)
  if #self.text - stop + new_stop ~= count then first, stop, new_stop = 0, #self.text, count end
  local new = vim.api.nvim_buf_get_lines(self.buf, first, new_stop, false)
  if self.edit.kind ~= "undoing" and is_undoing(self.buf) then
    settle(self)
    if self.on.starts then self.on.starts(self.text, true) end
    self.edit = UNDOING
  end
  if self.edit.kind == "undoing" then
    splice(self.text, first, stop, new)
    return
  end
  local e = editing(self)
  e.move = move_after(e, self.text, first, stop, new)
  local rows = e.rows or { first = first, stop = first, old = {} } ---@type agent.gen.EditedRows
  widen(rows, self.text, first, stop)
  rows.stop = rows.stop + #new - (stop - first)
  e.rows = rows
  splice(self.text, first, stop, new)
end

---@generic T
---@param buf  integer
---@param held T where they are now
---@param on   agent.gen.TimelineEvents<T>
---@return agent.gen.Timeline<T>
function M.start(buf, held, on)
  local seq = change_number(buf)
  ---@type agent.gen.Timeline<T>
  local self = setmetatable({
    buf = buf,
    text = vim.api.nvim_buf_get_lines(buf, 0, -1, false),
    states = { [seq] = { held = held } },
    seq = seq,
    edit = STILL,
    prune_at = seq + PRUNE_EVERY,
    stopped = false,
    on = on
  }, M)
  vim.api.nvim_buf_attach(buf, false, {
    on_bytes = function (_, _, _, row, col, _, old_rows, old_col, _, new_rows)
      if self.stopped then return true end
      if self.edit.kind ~= "undoing" then
        local e = editing(self)
        e.lined = e.lined and old_rows == 0 and new_rows == 0
      end
      if on.bytes then on.bytes(row, col, row + old_rows, old_rows == 0 and col + old_col or old_col) end
    end,
    on_lines = function (_, _, _, first, stop, new_stop)
      if self.stopped then return true end
      changed(self, first, stop, new_stop)
    end,
    on_changedtick = function ()
      settle(self)
      self.edit, self.seq = STILL, nil
    end,
    on_detach = function () self.stopped = true end,
    -- Without one, undoing past a reload of the file detaches.
    on_reload = function () self.stopped = self.stopped or self.edit.kind ~= "undoing" end
  })
  return self
end

function M:stop()
  self.stopped = true
end

---@generic T
---@param self agent.gen.Timeline<T>
---@return agent.gen.State<T> the one the buffer is at, the same table each time it is there
function M.state(self)
  settle(self)
  return arrive(self, self.seq or change_number(self.buf))
end

---@param fits fun(held: T): boolean
---@return boolean whether any undo state fits
function M:any(fits)
  return vim.iter(pairs(self.states)):any(function (_, state) return fits(state.held) end)
end

return M
