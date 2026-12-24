local util = require("agent.generate.util")

--- Arithmetic on the rows hunks hold, which come in lists by position.
---@class AgentGenerateSpans
local M = {}

--- Rows `first` to `stop` (exclusive) that a hunk holds, 0-based. Equal when
--- it only removed lines, from between rows `first - 1` and `first`.
---@class agent.gen.HunkSpan
---@field hunk   agent.gen.Hunk
---@field first  integer
---@field stop   integer
---@field before agent.gen.Part[] what the rows held before it
---@field notes  string[] why, from the headers of its block and the hunks it took in

--- A hunk by how far it is below the one before it, so that undo states share
--- those an edit only moved. Never changed in place.
---@class agent.gen.Held
---@field hunk   agent.gen.Hunk
---@field before agent.gen.Part[]
---@field notes  string[]
---@field above  integer rows between the two
---@field rows   integer

--- Longest run of changed lines worth pairing up, as that costs its square.
local PAIRED = 100

--- What a hunk's rows held before it: lines, and hunks it took in. One of
--- those accepted at an undo state without it keeps its own lines.
---@alias agent.gen.Part agent.gen.LinesPart | agent.gen.TakenPart

---@class agent.gen.LinesPart
---@field kind  "lines"
---@field lines string[]

---@class agent.gen.TakenPart
---@field kind   "taken"
---@field hunk   agent.gen.Hunk
---@field before agent.gen.Part[]
---@field lines  string[] its own

---@param spans agent.gen.HunkSpan[]
---@param like  agent.gen.Held[] of another state, to share those that are the same
---@return agent.gen.Held[]
function M.relative(spans, like)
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
function M.absolute(held)
  local out, row = {}, 0
  for i, k in ipairs(held) do
    local first = row + k.above
    row = first + k.rows
    out[i] = { hunk = k.hunk, before = k.before, notes = k.notes, first = first, stop = row }
  end
  return out
end

---@param parts agent.gen.Part[]
---@return string[] what declining the hunk they are of puts back
function M.original(parts)
  local only = #parts == 1 and parts[1]
  if only and only.kind == "lines" then return only.lines end
  local out = {}
  for _, p in ipairs(parts) do
    local undone = p.kind == "taken" and p.hunk.state ~= "accepted" and M.original(p.before)
    vim.list_extend(out, undone or p.lines)
  end
  return out
end

---@param t     agent.gen.HunkSpan
---@param first integer
---@param stop  integer
---@return agent.gen.HunkSpan
local function at(t, first, stop)
  return { hunk = t.hunk, first = first, stop = stop, before = t.before, notes = t.notes }
end

---@param t  agent.gen.HunkSpan
---@param by integer
---@return agent.gen.HunkSpan
local function moved(t, by)
  return at(t, t.first + by, t.stop + by)
end

--- Whether a change to rows `first`..`stop` (exclusive; equal for lines
--- inserted before `first`) takes in the hunk at `t`. Lines inserted right
--- above or below a hunk stay apart. Removed lines touching the change join
--- it, as nothing would tell which side of it they went back to.
---@param t     agent.gen.HunkSpan
---@param first integer
---@param stop  integer
---@return boolean
function M.overlaps(t, first, stop)
  if t.first == t.stop and first == stop then return t.first == first end
  if t.first == t.stop then return first <= t.first and t.first <= stop end
  if first == stop then return t.first < first and first < t.stop end
  return t.first < stop and first < t.stop
end

---@param t     agent.gen.HunkSpan
---@param first integer
---@param stop  integer
---@return boolean
function M.touches(t, first, stop)
  return t.first == stop or t.stop == first
end

--- Rows `first`..`stop` and the hunks in them, as one hunk would hold them.
---@class agent.gen.Claim
---@field first  integer
---@field stop   integer
---@field before agent.gen.Part[]
---@field notes  string[] the hunks', by position
---@field taken  agent.gen.HunkSpan[]

---@param taken agent.gen.HunkSpan[]
---@param first integer
---@param stop  integer
---@param lines fun(first: integer, stop: integer): string[] the buffer's
---@return agent.gen.Claim
function M.merge(taken, first, stop, lines)
  for _, t in ipairs(taken) do
    first, stop = math.min(first, t.first), math.max(stop, t.stop)
  end
  local before, notes, row = {}, {}, first ---@type agent.gen.Part[], string[], integer
  for _, t in ipairs(taken) do
    if row < t.first then table.insert(before, { kind = "lines", lines = lines(row, t.first) }) end
    table.insert(before, { kind = "taken", hunk = t.hunk, before = t.before, lines = lines(t.first, t.stop) })
    vim.list_extend(notes, t.notes)
    row = t.stop
  end
  if row < stop then table.insert(before, { kind = "lines", lines = lines(row, stop) }) end
  return { first = first, stop = stop, before = before, notes = notes, taken = taken }
end

--- Takes `taken` out and puts `put` in their place, or at its own with none.
--- `added` lines went in there, so the hunks below move by as much.
---@param spans agent.gen.HunkSpan[]
---@param taken agent.gen.Hunk[]
---@param put?  agent.gen.HunkSpan
---@param added integer
---@return agent.gen.HunkSpan[]
function M.swap(spans, taken, put, added)
  local gone = {}
  for _, h in ipairs(taken) do gone[h] = true end
  local out, below = {}, false
  for _, t in ipairs(spans) do
    if gone[t.hunk] then
      below = true
    else
      below = below or (#taken == 0 and put ~= nil and t.first >= put.stop - added)
      if below and put then
        table.insert(out, put)
        put = nil
      end
      table.insert(out, below and moved(t, added) or t)
    end
  end
  if put then table.insert(out, put) end
  return out
end

--- Has `hunk` hold the claimed rows, which `added` lines went into, instead
--- of the hunks in them.
---@param spans agent.gen.HunkSpan[]
---@param c     agent.gen.Claim
---@param hunk  agent.gen.Hunk
---@param added integer
---@return agent.gen.HunkSpan[]
function M.put(spans, c, hunk, added)
  local taken = vim.tbl_map(function (t) return t.hunk end, c.taken)
  local span = { hunk = hunk, first = c.first, stop = c.stop + added, before = c.before, notes = c.notes }
  return M.swap(spans, taken, span, added)
end

--- Where a hunk is to rows `first`..`last` (exclusive) being replaced:
--- "torn" when only a part of the rows is its own. Lines inserted at a gap
--- go below it.
---@param t     agent.gen.HunkSpan
---@param first integer
---@param last  integer
---@return "above" | "below" | "around" | "torn"
local function side(t, first, last)
  if t.first == t.stop then
    if t.first <= first then return "above" end
    return last <= t.first and "below" or "torn"
  end
  if t.first <= first and last <= t.stop then
    local at_edge = first == last and (first == t.first and t.hunk.state ~= "writing" or first == t.stop)
    if not at_edge then return "around" end
  end
  if last <= t.first then return "below" end
  if t.stop <= first then return "above" end
  return "torn"
end

---@class agent.gen.Change
---@field buf   integer
---@field first integer
---@field old   string[]
---@field new   string[]

---@param c           agent.gen.Change
---@param opts        vim.text.diff.Opts
---@return agent.gen.Change[]
local function diff(c, opts)
  local out = {} ---@type agent.gen.Change[]
  ---@param a   integer
  ---@param old integer
  ---@param b   integer
  ---@param new integer
  ---@return integer
  opts.on_hunk = function (a, old, b, new)
    a, b = old == 0 and a or a - 1, new == 0 and b or b - 1
    table.insert(out, {
      buf = c.buf,
      first = c.first + a,
      old = vim.list_slice(c.old, a + 1, a + old),
      new = vim.list_slice(c.new, b + 1, b + new)
    })
    return 0
  end
  vim.text.diff(util.as_text(c.old), util.as_text(c.new), opts)
  return out
end

--- A formatter may replace the whole buffer to change one line. Lines that
--- only differ in whitespace count as the same.
---@param c agent.gen.Change
---@return agent.gen.Change[]
local function changes_in(c)
  if #c.old == 0 or #c.new == 0 then return { c } end
  return diff(c, { ignore_whitespace = true })
end

---@param c agent.gen.Change
---@return boolean whether each new line takes the place of the old one at its row
local function line_by_line(c)
  if #c.old ~= #c.new or #c.old > PAIRED then return false end
  return vim.iter(diff(c, { linematch = 2 * PAIRED })):all(function (d) return #d.old == #d.new end)
end

--- With a part of its rows replaced by lines that may be its own or not, a
--- hunk takes in the whole change, so declining it puts back all of it.
---@param spans agent.gen.HunkSpan[]
---@param c     agent.gen.Change
---@param torn  agent.gen.HunkSpan[]
---@return agent.gen.HunkSpan[]
local function absorb(spans, c, torn)
  local claim = M.merge(torn, c.first, c.first + #c.old, function (first, stop)
    return vim.list_slice(c.old, first - c.first + 1, stop - c.first)
  end)
  -- Its run goes on writing into the hunk it has.
  local writing = vim.iter(torn):find(function (t) return t.hunk.state == "writing" end)
  return M.put(spans, claim, writing and writing.hunk or { state = "pending", buf = c.buf }, #c.new - #c.old)
end

---@param spans agent.gen.HunkSpan[]
---@param c      agent.gen.Change
---@param paired boolean whether new lines may be at the rows of the old ones
---@return agent.gen.HunkSpan[]
local function apply(spans, c, paired)
  local last, by = c.first + #c.old, #c.new - #c.old
  local torn = vim.tbl_filter(function (t) return side(t, c.first, last) == "torn" end, spans)
  if #torn > 0 and #c.new > 0 and not (paired and line_by_line(c)) then return absorb(spans, c, torn) end
  return vim.tbl_map(function (t)
    local where = side(t, c.first, last)
    if where == "above" or by == 0 then return t end
    if where == "below" then return moved(t, by) end
    if where == "around" then return at(t, t.first, t.stop + by) end
    return at(t, math.min(t.first, c.first), math.max(t.stop, last) + by)
  end, spans)
end

--- Whether a line went from one change to another with either in a hunk, as
--- when a formatter sorts lines.
---@param changes agent.gen.Change[]
---@param spans   agent.gen.HunkSpan[]
---@return boolean
local function moves_line(changes, spans)
  local put = {} ---@type table<string, agent.gen.Change>
  local held = {} ---@type table<agent.gen.Change, boolean>
  for _, c in ipairs(changes) do
    held[c] = vim.iter(spans):any(function (t)
      local where = side(t, c.first, c.first + #c.old)
      return where == "around" or where == "torn"
    end)
    for _, line in ipairs(c.new) do
      local text = vim.trim(line)
      if not (put[text] and held[put[text]]) then put[text] = c end
    end
  end
  put[""] = nil
  for _, c in ipairs(changes) do
    for _, line in ipairs(c.old) do
      local to = put[vim.trim(line)]
      if to and to ~= c and (held[c] or held[to]) then return true end
    end
  end
  return false
end

---@param whole   agent.gen.Change
---@param changes agent.gen.Change[]
---@return agent.gen.Change from the first of its changes to the last
local function as_one(whole, changes)
  local first, last = changes[1] or whole, changes[#changes] or whole
  local above, below = first.first - whole.first, whole.first + #whole.old - last.first - #last.old
  return {
    buf = whole.buf,
    first = first.first,
    old = vim.list_slice(whole.old, above + 1, #whole.old - below),
    new = vim.list_slice(whole.new, above + 1, #whole.new - below)
  }
end

--- A buffer that lost all its lines still shows an empty row. To a hunk that
--- held some of them, that is no line put in their place.
---@param spans agent.gen.HunkSpan[]
---@param edit  agent.gen.Edit
---@return string[]
local function put_in(spans, edit)
  local count = #edit.old
  if not (edit.whole and #edit.new == 1 and edit.new[1] == "" and count > 1) then return edit.new end
  local partly = vim.iter(spans):any(function (t) return t.stop > 0 and t.stop - t.first < count end)
  return partly and {} or edit.new
end

--- Where hunks are once a buffer had an edit.
---@param buf   integer
---@param spans agent.gen.HunkSpan[]
---@param edit  agent.gen.Edit
---@return agent.gen.HunkSpan[]
function M.carry(buf, spans, edit)
  local first, old, new = edit.first, edit.old, put_in(spans, edit)
  local whole = { buf = buf, first = first, old = old, new = new } ---@type agent.gen.Change
  local torn = false
  for _, t in ipairs(spans) do torn = torn or side(t, first, first + #old) == "torn" end
  if not torn then return #old == #new and spans or apply(spans, whole, true) end
  local changes = changes_in(whole)
  if moves_line(changes, spans) then return apply(spans, as_one(whole, changes), false) end
  for i = #changes, 1, -1 do spans = apply(spans, changes[i], true) end
  return spans
end

return M
