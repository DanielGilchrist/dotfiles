local util = require("agent.generate.util")
local words = require("agent.generate.words")

--- Where rows went when an edit replaced them, by the words on them, as a
--- formatter may replace the whole buffer to change one line. No buffers.
---@class agent.gen.Moved
---@field edit agent.gen.Edit
---@field rows table<integer, agent.gen.Rows?> by index in `edit.old`, nil when the line is gone
---@field gaps table<integer, integer> where one that is gone was, as an index in `edit.new`
---@field old  table<integer, agent.gen.Linked[]> words by index in `edit.old`
---@field new  table<integer, agent.gen.Linked[]>
local M = {}
M.__index = M

--- Rows `first` to `stop` (exclusive). Equal for a blank line taken out from
--- between lines that stayed.
---@class agent.gen.Rows
---@field first integer
---@field stop  integer

--- Where the lines a reply may name are, by their number as Claude saw them.
--- Not in either once it is gone. Several share a row they were joined on.
---@class agent.gen.Lines
---@field first table<integer, integer>
---@field stop  table<integer, integer> exclusive, `first` as in `agent.gen.Rows`

---@class agent.gen.Linked
---@field at    integer index of its line
---@field s     integer 0-based start byte
---@field e     integer exclusive end byte
---@field text  string
---@field twin? agent.gen.Linked the same word on the other side

---@param lines string[]
---@param at    integer 0-based
---@return string
local function line_at(lines, at)
  return lines[at + 1] or ""
end

---@param line string
---@param at   integer its index
---@return agent.gen.Linked[]
local function read(line, at)
  local out = {}
  for _, t in ipairs(words.tokens(line)) do
    local text = line:sub(t.s + 1, t.e)
    if text:find("%S") then table.insert(out, { at = at, s = t.s, e = t.e, text = text }) end
  end
  return out
end

---@param list agent.gen.Linked[]
---@return string[]
local function texts(list)
  return vim.tbl_map(function (w) return w.text end, list)
end

---@param self agent.gen.Moved
---@param old  integer[] lines, by index
---@param new  integer[]
local function link(self, old, new)
  local was, is = {}, {} ---@type agent.gen.Linked[], agent.gen.Linked[]
  for _, at in ipairs(old) do
    self.old[at] = read(line_at(self.edit.old, at), at)
    vim.list_extend(was, self.old[at])
  end
  for _, at in ipairs(new) do
    self.new[at] = read(line_at(self.edit.new, at), at)
    vim.list_extend(is, self.new[at])
  end
  for i, j in util.same(util.diff(texts(was), texts(is)), #was) do
    local w, n = was[i], is[j]
    if w and n then w.twin, n.twin = n, w end
  end
end

--- Signs count less than any word, as a formatter changes quotes and commas.
---@param list agent.gen.Linked[]
---@return number how much of the text is linked, of 1, not a number when it is blank
local function linked(list)
  local size, found = 0, 0 ---@type number, number
  for _, w in ipairs(list) do
    local weight = w.text:find("^[%w_]") and #w.text or 0.01
    size = size + weight
    if w.twin then found = found + weight end
  end
  return found / size
end

--- A line is where nearly all of it went, as two of one kind already share half,
--- unless most of what is there now is new.
---@param self agent.gen.Moved
---@param list agent.gen.Linked[]
---@return agent.gen.Rows?
local function rows_of(self, list)
  local first, last ---@type integer?, integer?
  for _, w in ipairs(list) do
    if w.twin then first, last = first or w.twin.at, w.twin.at end
  end
  if not (first and last and linked(list) >= 0.75) then return end
  for at = first, last do
    local there = self.new[at]
    if not (there and linked(there) >= 0.5) then return end
  end
  return { first = first, stop = last + 1 }
end

---@param list string[]
---@return table<string, integer?> index of each that is there once and isn't blank
local function single(list)
  local at, twice = {}, { [""] = true } ---@type table<string, integer?>, table<string, true>
  for i, text in ipairs(list) do
    if at[text] then twice[text] = true end
    at[text] = i - 1
  end
  for text in pairs(twice) do at[text] = nil end
  return at
end

--- Lines and their equals on the other side, by index. One of several equal
--- ones that may be any of them is "unclear".
---@alias agent.gen.Pairs table<integer, integer | "unclear" | nil>

---@class agent.gen.Same
---@field was string[] the old lines without their blanks, as a formatter changes those
---@field is  string[]
---@field old agent.gen.Pairs
---@field new agent.gen.Pairs
---@field leaning table<integer, true?> old ones that only the line on one side of them tells apart

---@param side agent.gen.Pairs
---@param at   integer | "unclear" | nil
local function blur(side, at)
  if at and at ~= "unclear" then side[at] = "unclear" end
end

--- Adds the equal lines right below and above ones that are known, unless the
--- two disagree. A blank one goes with the line above it.
---@param same  agent.gen.Same
---@param known table<integer, agent.gen.Rows>
local function spread(same, known)
  local was, is = same.was, same.is
  local old, new = {}, {} ---@type agent.gen.Pairs, agent.gen.Pairs
  ---@param i integer
  ---@param j integer
  local function pair(i, j)
    local to, from = old[i], new[j]
    if to == j then
      same.leaning[i] = nil
      return
    end
    if not (to or from) then
      old[i], new[j], same.leaning[i] = j, i, true
    elseif was[i + 1] ~= "" then
      blur(new, to)
      blur(old, from)
      old[i], new[j] = "unclear", "unclear"
    end
  end
  ---@param i  integer
  ---@param j  integer
  ---@param by 1 | -1
  local function walk(i, j, by)
    while was[i + 1] and was[i + 1] == is[j + 1] and not (same.old[i] or same.new[j]) do
      pair(i, j)
      i, j = i + by, j + by
    end
  end
  for i, rows in pairs(known) do walk(i + 1, rows.stop, 1) end
  for i, rows in pairs(known) do walk(i - 1, rows.first - 1, -1) end
  for i, j in pairs(old) do same.old[i] = j end
  for j, i in pairs(new) do same.new[j] = i end
end

---@param same  agent.gen.Same
---@param i     integer
---@param stop  integer exclusive
---@param j     integer
---@param below integer exclusive
---@return table<integer, integer> those from `i` with those from `j`, none unless all but the blank ones are equal
local function equal_between(same, i, stop, j, below)
  local was, is, out = same.was, same.is, {}
  while true do
    while i < stop and was[i + 1] == "" do i = i + 1 end
    while j < below and is[j + 1] == "" do j = j + 1 end
    if i >= stop and j >= below then return out end
    if i >= stop or j >= below or was[i + 1] ~= is[j + 1] then return {} end
    out[i] = j
    i, j = i + 1, j + 1
  end
end

--- Adds the lines between two known ones when both sides have the same there.
---@param same  agent.gen.Same
---@param known table<integer, agent.gen.Rows?>
local function pair_between(same, known)
  local from, to = 0, 0
  for at = 0, #same.was do
    local rows = known[at]
    if rows then
      for i, j in pairs(equal_between(same, from, at, to, rows.first)) do
        known[i], same.old[i], same.new[j] = { first = j, stop = j + 1 }, j, i
      end
      from, to = at + 1, rows.stop
    end
  end
end

--- A line that is there once on both sides is the same one wherever it went,
--- as after `:sort`.
---@param edit agent.gen.Edit
---@return agent.gen.Same
local function same_lines(edit)
  ---@param line string
  ---@return string
  local function solid(line) return (line:gsub("%s+", "")) end
  local same = { was = vim.tbl_map(solid, edit.old), is = vim.tbl_map(solid, edit.new), old = {}, new = {}, leaning = {} } ---@type agent.gen.Same
  local once, count = single(same.is), #same.was
  local known = { [-1] = { first = -1, stop = 0 }, [count] = { first = #same.is, stop = #same.is + 1 } } ---@type table<integer, agent.gen.Rows>
  for text, i in pairs(single(same.was)) do
    local j = once[text]
    if j then known[i], same.old[i], same.new[j] = { first = j, stop = j + 1 }, j, i end
  end
  pair_between(same, known)
  spread(same, known)
  return same
end

---@param lines string[]
---@param same  agent.gen.Pairs
---@param there string[] the other side
---@param back  agent.gen.Pairs
---@return fun(start: integer, count: integer): integer[] indexes of those in a hunk that no line is left to equal
local function changed_in(lines, same, there, back)
  local left = {} ---@type table<string, true>
  for i, text in ipairs(there) do
    if not back[i - 1] then left[text] = true end
  end
  return function (start, count)
    local out = {}
    for i = start, start + count - 1 do
      if not (same[i - 1] or left[lines[i]]) then table.insert(out, i - 1) end
    end
    return out
  end
end

--- A line's last words may be on rows left out above, as the `end` of one a
--- formatter split is when another `end` is there.
---@param self agent.gen.Moved
---@param same agent.gen.Same
---@param list agent.gen.Linked[]
---@return boolean whether the rows below it are its last words, or have none of them
local function link_rest(self, same, list)
  local last, rest = nil, {} ---@type agent.gen.Linked?, agent.gen.Linked[]
  for _, w in ipairs(list) do
    if w.twin then last, rest = w.twin, {} else table.insert(rest, w) end
  end
  if not last then return true end
  local below, rows, at = {}, {}, last.at + 1 ---@type agent.gen.Linked[], table<integer, agent.gen.Linked[]>, integer
  while #below < #rest and at < #same.is and not (same.new[at] or self.new[at]) do
    local row = read(line_at(self.edit.new, at), at)
    vim.list_extend(below, row)
    rows[at], at = row, at + 1
  end
  local wanted = texts(rest)
  if not vim.deep_equal(wanted, texts(below)) then
    return not vim.iter(below):any(function (w) return vim.tbl_contains(wanted, w.text) end)
  end
  for i, w in ipairs(rest) do
    local n = below[i]
    if n then w.twin, n.twin = n, w end
  end
  for row, found in pairs(rows) do self.new[row] = found end
  return true
end

--- The rest go by their words, between lines that are the same.
---@param self agent.gen.Moved
---@param same agent.gen.Same
---@return table<integer, agent.gen.Rows> of those found, by index
local function find_changed(self, same)
  local a, b, found = {}, {}, {} ---@type string[], string[], table<integer, agent.gen.Rows>
  for i in ipairs(same.was) do a[i] = "-" .. i end
  for j in ipairs(same.is) do b[j] = "+" .. j end
  for i, j in pairs(same.old) do
    if type(j) == "number" then b[j + 1] = a[i + 1] end
  end
  local was, is = changed_in(same.was, same.old, same.is, same.new), changed_in(same.is, same.new, same.was, same.old)
  for _, h in ipairs(util.diff(a, b)) do
    local changed = was(h[1], h[2])
    link(self, changed, is(h[3], h[4]))
    for _, at in ipairs(changed) do
      if link_rest(self, same, self.old[at]) then found[at] = rows_of(self, self.old[at]) end
    end
  end
  return found
end

--- With an equal line left on both sides, the ones that lean on one neighbour
--- may be that one too.
---@param same agent.gen.Same
local function drop_leaning(same)
  local left, twice = {}, {} ---@type table<string, true>, table<string, true>
  for j, text in ipairs(same.is) do
    if type(same.new[j - 1]) ~= "number" and text ~= "" then left[text] = true end
  end
  for i, text in ipairs(same.was) do
    if type(same.old[i - 1]) ~= "number" and left[text] then twice[text] = true end
  end
  for i in pairs(same.leaning) do
    if twice[same.was[i + 1]] then same.old[i] = "unclear" end
  end
end

--- A blank line taken out from next to one that stayed is between its rows.
---@param self agent.gen.Moved
local function find_gaps(self)
  local gap, stays = 0, true
  for at, line in ipairs(self.edit.old) do
    at = at - 1
    local rows, below = self.rows[at], self.rows[at + 1]
    self.gaps[at] = gap
    stays = stays or below ~= nil and below.first == gap
    if not rows and stays and vim.trim(line) == "" then
      rows = { first = gap, stop = gap }
      self.rows[at] = rows
    end
    stays = rows ~= nil
    if rows then gap = rows.stop end
  end
end

---@param edit agent.gen.Edit
---@return agent.gen.Moved
function M.by(edit)
  local self = setmetatable({ edit = edit, rows = {}, gaps = {}, old = {}, new = {} }, M)
  local swapped, count = edit.swapped, #edit.old
  if swapped then
    for at = 0, count - 1 do
      local to = at < swapped and at + count - swapped or at - swapped
      self.rows[at] = { first = to, stop = to + 1 }
    end
    return self
  end
  local same = same_lines(edit)
  self.rows = find_changed(self, same)
  spread(same, self.rows)
  drop_leaning(same)
  for at, to in pairs(same.old) do
    if type(to) == "number" then self.rows[at] = { first = to, stop = to + 1 } end
  end
  find_gaps(self)
  return self
end

---@param row integer
---@return integer? first, integer? stop nil when the line there is gone
function M:row(row)
  local edit = self.edit
  if row < edit.first then return row, row + 1 end
  if row >= edit.first + #edit.old then
    row = row + #edit.new - #edit.old
    return row, row + 1
  end
  local rows = self.rows[row - edit.first]
  if rows then return edit.first + rows.first, edit.first + rows.stop end
end

--- After the word before it, or at the end of its line, which may have got
--- a comma.
---@param at  integer
---@param to  agent.gen.Rows
---@param col integer
---@return integer at, integer col
function M:within(at, to, col)
  if not self.old[at] then link(self, { at }, { to.first }) end
  local list, before = self.old[at], nil ---@type agent.gen.Linked[], agent.gen.Linked?
  for _, w in ipairs(list) do
    if w.s < col and w.twin then before = w end
  end
  local last = list[#list]
  local ends = not last or last.s < col and last.e <= col
  local twin = before and before.twin
  if not (before and twin) then
    local row = ends and to.stop - 1 or to.first
    local size = #line_at(self.edit.new, row)
    return row, ends and size or math.min(col, size)
  end
  local line, here = line_at(self.edit.new, twin.at), self.new[twin.at]
  if ends and vim.iter(here):all(function (w) return w.s <= twin.s or not w.twin end) then
    return twin.at, #line
  end
  local blanks = #line:sub(twin.e + 1):gsub("%S.*", "")
  return twin.at, twin.s + math.min(col - before.s, before.e - before.s) + math.min(math.max(col - before.e, 0), blanks)
end

---@param row integer
---@param col integer
---@return integer row, integer col
---@return boolean gone whether its line is, which leaves it before the next one
function M:point(row, col)
  local edit = self.edit
  local at = row - edit.first
  if at < 0 or at >= #edit.old then return self:row(row) --[[@as integer]], col, false end
  local to = self.rows[at]
  if not to or to.first == to.stop then return edit.first + (to and to.first or self.gaps[at]), 0, true end
  at, col = self:within(at, to, col)
  return edit.first + at, col, false
end

--- No rows stay right below the line above them.
---@param first integer
---@param stop  integer exclusive
---@return integer? first, integer? stop nil when all of them are gone
function M:span(first, stop)
  if first == stop then
    local _, below = self:row(first - 1)
    local row = below or self:point(first, 0)
    return row, row
  end
  local from, to ---@type integer?, integer?
  for row = first, stop - 1 do
    local a, b = self:row(row)
    if a and b then from, to = math.min(from or a, a), math.max(to or b, b) end
  end
  return from, to
end

---@param was agent.gen.Lines
---@return agent.gen.Lines
function M:lines(was)
  local first, stop = {}, {}
  for line, row in pairs(was.first) do first[line], stop[line] = self:span(row, was.stop[line]) end
  return { first = first, stop = stop }
end

return M
