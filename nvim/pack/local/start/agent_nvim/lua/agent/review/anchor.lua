--- Finds the lines a comment is about again, in a file that has changed since.
---@class AgentReviewAnchor
local M = {}

---@class agent.review.Place Where a comment is now
---@field kind "file" | "found" | "outdated" On the whole file, on its lines, or on a guess at where they were
---@field lnum integer
---@field last integer

--- The lines of a file without their indent, so code that is only indented
--- anew is the same.
---@class agent.review.Text
---@field lines string[] As they are
---@field at    table<integer, string?>
---@field rows  fun(): table<string, integer[]?> The rows each line is at

--- How many lines are remembered on each side.
local REACH = 5
--- How many new lines there can be between the code and one side of it.
local SLACK = 10
--- Stands for what is right above the first line and right below the last.
local EDGE = "\0"

---@param lines string[]
---@return agent.review.Text
function M.text(lines)
  local count = #lines
  ---@type table<integer, string?>
  local at = setmetatable({ [0] = EDGE, [count + 1] = EDGE }, {
    __index = function (cache, row)
      local line = lines[row]
      local text = line and vim.trim(line)
      cache[row] = text
      return text
    end
  })
  ---@type table<string, integer[]?>?
  local rows
  return {
    lines = lines,
    at = at,
    rows = function ()
      if rows then return rows end
      rows = {}
      for row = 0, count + 1 do
        local line = at[row]
        if line then
          local same = rows[line] or {}
          rows[line] = same
          same[#same + 1] = row
        end
      end
      return rows
    end
  }
end

---@param text  agent.review.Text
---@param known string[]
---@param first integer
---@return boolean whether `text` has the lines `known` at `first`
local function has(text, known, first)
  for i, line in ipairs(known) do
    if text.at[first + i - 1] ~= line then return false end
  end
  return true
end

---@param text agent.review.Text
---@param code string[]
---@return integer[] rows
local function copies_of(text, code)
  return vim.tbl_filter(function (row) return has(text, code, row) end, text.rows()[code[1]] or {})
end

---@param text agent.review.Text
---@param code string[]
---@return true? alone nil when there are other lines like `code`
local function alone_in(text, code)
  return #copies_of(text, code) < 2 or nil
end

--- What tells the lines at `first` from equal ones.
---@param text  agent.review.Text
---@param first integer
---@param count integer
---@return agent.review.Around
function M.around(text, first, count)
  local lines = text.lines
  local code = vim.tbl_map(vim.trim, vim.list_slice(lines, first, first + count - 1))
  return {
    before = vim.list_slice(lines, math.max(first - REACH, 1), first - 1),
    after = vim.list_slice(lines, first + count, first + count + REACH - 1),
    alone = alone_in(text, code)
  }
end

--- Keeps in mind when there are others like the lines of `anchor` by now.
---@param anchor agent.review.Lines
---@param text   agent.review.Text
function M.note_copies(anchor, text)
  local around = anchor.around
  if around and around.alone then around.alone = alone_in(text, vim.tbl_map(vim.trim, anchor.code)) end
end

--- How much a line says about where it is.
---@param line string
---@return integer
local function weight(line)
  return #line + 1
end

--- For what is all or most of the lines that say anything, however long.
---@param line string
---@return integer
local function each(line)
  return line == "" and 0 or 1
end

---@param text  agent.review.Text
---@param known string[]
---@param first integer
---@param by    fun(line: string): integer What a line counts for
---@return boolean whether `text` has more than half of the lines `known` at `first`
local function has_most(text, known, first, by)
  local sum, there = 0, 0
  for i, line in ipairs(known) do
    sum = sum + by(line)
    if text.at[first + i - 1] == line then there = there + by(line) end
  end
  return sum == 0 or there > sum / 2
end

--- How much of the lines `known` there is wherever there is any, by the row
--- of the first of them.
---@param text  agent.review.Text
---@param known string[]
---@return table<integer, integer> weights, number half what most of them weighs more than
local function overlaps(text, known)
  ---@type table<integer, integer>
  local weights = {}
  local sum = 0
  for i, line in ipairs(known) do
    sum = sum + weight(line)
    ---@type integer[]
    local rows = text.rows()[line] or {}
    for _, row in ipairs(rows) do
      local first = row - i + 1
      weights[first] = (weights[first] or 0) + weight(line)
    end
  end
  return weights, sum / 2
end

---@class agent.review.Spot
---@field kind  "found" | "outdated"
---@field lnum  integer
---@field last  integer
---@field score integer

---@param spot agent.review.Spot
---@param best agent.review.Spot?
---@param hint integer
---@return agent.review.Spot
local function better(spot, best, hint)
  if not best or spot.score ~= best.score then return best and best.score > spot.score and best or spot end
  local far, near = math.abs(spot.lnum - hint), math.abs(best.lnum - hint)
  return (far < near or far == near and spot.lnum < best.lnum) and spot or best
end

---@param text   agent.review.Text
---@param code   string[]
---@param before string[]
---@param after  string[]
---@param copies integer[]
---@param hint   integer
---@return agent.review.Spot? spot the one with the most of the lines around it, then the nearest
local function likeliest(text, code, before, after, copies, hint)
  local size = #code
  local above, half_above = overlaps(text, before)
  local below, half_below = overlaps(text, after)
  ---@type agent.review.Spot?
  local best
  for _, row in ipairs(copies) do
    local up, down = 0, 0
    for shift = 0, SLACK do
      up = math.max(up, above[row - shift - #before] or 0)
      down = math.max(down, below[row + size + shift] or 0)
    end
    best = better({ kind = "found", lnum = row, last = row + size - 1, score = up + down }, best, hint)
  end
  for first, down in pairs(below) do
    if down > half_below then best = better({ kind = "outdated", lnum = first, last = first, score = down }, best, hint) end
  end
  for first, up in pairs(above) do
    local row = first + #before
    if up > half_above then
      best = better({ kind = "outdated", lnum = row, last = row, score = up }, best, hint)
      for rows = 0, size + SLACK do
        if rows >= size and has(text, code, row + rows - size) then break end
        local down = below[row + rows] or 0
        if down > half_below then
          best = better({ kind = "outdated", lnum = row, last = row + rows - 1, score = up + down }, best, hint)
        end
      end
    end
  end
  return best
end

--- Where the lines of a file went when it changed.
---@param before string[]
---@param after  string[]
---@return fun(lnum: integer): integer follow The nearest line that is left, for one that isn't
function M.follow(before, after)
  if #before == 0 or #after == 0 then return function (lnum) return lnum end end
  local old, new = table.concat(before, "\n") .. "\n", table.concat(after, "\n") .. "\n"
  ---@type [integer, integer, integer, integer][]
  local hunks = {}
  vim.text.diff(old, new, {
    ignore_whitespace = true,
    on_hunk = function (...) hunks[#hunks + 1] = { ... } end
  })
  return function (lnum)
    local moved = 0
    for _, hunk in ipairs(hunks) do
      local first, count, new_first, new_count = hunk[1], hunk[2], hunk[3], hunk[4]
      if count == 0 then first = first + 1 end
      if new_count == 0 then new_first = new_first + 1 end
      if lnum < first then break end
      if lnum < first + count then
        return lnum - first < count / 2 and new_first or math.max(new_first + new_count - 1, new_first)
      end
      moved = new_first + new_count - first - count
    end
    return lnum + moved
  end
end

---@param text   agent.review.Text
---@param code   string[]
---@param before string[]
---@param after  string[]
---@param first  integer
---@return boolean whether `code` is at `first`, with all the lines on one side of it and most on the other
local function still_at(text, code, before, after, first)
  local above, below = first - #before, first + #code
  if not has(text, code, first) then return false end
  return has(text, before, above) and has_most(text, after, below, weight)
    or has(text, after, below) and has_most(text, before, above, weight)
end

--- The same with new lines next to `code`, or one long line that changed.
---@param text   agent.review.Text
---@param code   string[]
---@param before string[]
---@param after  string[]
---@param first  integer
---@return boolean
local function nearly_at(text, code, before, after, first)
  local above, below = first - #before, first + #code
  local whole_above, whole_below = has(text, before, above), has(text, after, below)
  for shift = 0, SLACK do
    if whole_above and has_most(text, after, below + shift, each) then return true end
    if whole_below and has_most(text, before, above - shift, each) then return true end
  end
  return false
end

--- Where the lines of `anchor` are in `text`. They are found
--- - at `hint`, with all the lines on one side of them and most on the other
--- - at `hint`, with new lines before the other side or one long line changed,
---   if that is so nowhere else
--- - in one other place that has all the lines on both sides
--- - if there never were others like them, unless the lines that were around
---   them are more elsewhere. Moved and written anew look the same then.
---@param anchor agent.review.Lines
---@param text   agent.review.Text
---@param hint   integer
---@return agent.review.Place place
---@return boolean certain whether the lines around it say so
function M.locate(anchor, text, hint)
  local size, count = #anchor.code, #text.lines
  ---@param kind  "found" | "outdated"
  ---@param first integer
  ---@param last? integer
  ---@return agent.review.Place
  local function place(kind, first, last)
    last = last or first + size - 1
    if count > 0 then first, last = math.min(first, count), math.min(last, count) end
    first = math.max(first, 1)
    return { kind = kind, lnum = first, last = math.max(last, first) }
  end

  local code, around = vim.tbl_map(vim.trim, anchor.code), anchor.around
  ---@type string[], string[]
  local before, after = {}, {}
  if around then
    before, after = vim.tbl_map(vim.trim, around.before), vim.tbl_map(vim.trim, around.after)
    if #before < REACH then table.insert(before, 1, EDGE) end
    if #after < REACH then after[#after + 1] = EDGE end
  end

  if still_at(text, code, before, after, hint) then return place("found", hint), true end
  local copies = copies_of(text, code)
  local near = vim.tbl_filter(function (row) return nearly_at(text, code, before, after, row) end, copies)
  if #near == 1 and near[1] == hint then return place("found", hint), true end
  if around then
    local same = vim.tbl_filter(function (row)
      return has(text, before, row - #before) and has(text, after, row + size)
    end, copies)
    if #same == 1 then return place("found", same[1]), true end
  end

  local guess = likeliest(text, code, before, after, copies, hint)
  if not guess then return place("outdated", hint), false end
  local alone = around ~= nil and around.alone and #copies == 1
  return place(alone and guess.kind or "outdated", guess.lnum, guess.last), false
end

return M
