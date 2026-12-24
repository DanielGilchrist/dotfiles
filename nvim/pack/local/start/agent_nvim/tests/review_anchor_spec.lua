local t = require("t")
local h = require("helpers")
local anchors = require("agent.review.anchor")

local FILE = {
  "local M = {}",
  "",
  "function M.first(list)",
  "  if #list == 0 then",
  "    return nil",
  "  end",
  "  return list[1]",
  "end",
  "",
  "function M.last(list)",
  "  local size = #list",
  "  if size == 0 then",
  "    return nil",
  "  end",
  "  return list[size]",
  "end",
  "",
  "return M"
}

---@param first integer
---@param last  integer
---@return agent.review.Lines
local function on(first, last)
  return {
    kind = "lines",
    lnum = first,
    code = vim.list_slice(FILE, first, last),
    around = anchors.around(anchors.text(FILE), first, last - first + 1)
  }
end

--- The file with the lines `first` to `last` replaced.
---@param first integer
---@param last  integer
---@param lines string[]
---@param from? string[] What to change instead of the file
---@return string[]
local function with(first, last, lines, from)
  local out = vim.list_slice(from or FILE, 1, first - 1)
  vim.list_extend(out, lines)
  return vim.list_extend(out, from or FILE, last + 1)
end

---@param count integer
---@return string[]
local function new(count)
  local out = {}
  for i = 1, count do out[i] = "new " .. i end
  return out
end

---@param lines string[]
---@return string[]
local function indented(lines)
  return vim.tbl_map(function (line) return "\t" .. line end, lines)
end

---@class tests.Anchored
---@field [1]  string
---@field [2]  agent.review.Lines
---@field [3]  string[] The file now
---@field [4]  integer  Where it is found, or the first line of the guess
---@field last? integer Set when it is outdated
---@field hint? integer Where to look first, instead of the saved line

---@type tests.Anchored[]
local cases = {
  { "nothing changed", on(5, 5), FILE, 5 },
  { "lines came above", on(7, 7), with(1, 0, new(30)), 37 },
  { "lines above are gone", on(15, 15), with(1, 9, {}), 6 },
  { "the hint is at an equal line now", on(13, 13), with(1, 0, new(8)), 21 },
  { "one of the lines around it changed", on(5, 5), with(4, 4, new(1)), 5 },
  { "lines came around the only such one", on(7, 7), with(7, 7, { "new 1", "  return list[1]", "new 2" }), 8 },
  { "lines came around it, and an equal line is near", on(5, 5), with(5, 5, { "new 1", "    return nil", "new 2" }), 6, last = 6 },
  { "a line on both sides changed, and an equal line is near", on(5, 5), with(4, 6, { "x", "    return nil", "y" }), 5, last = 5 },
  { "everything is indented anew", on(12, 14), indented(FILE), 12 },
  { "it is indented anew and wrapped", on(7, 7), with(7, 7, { "  if x then", "    return list[1]", "  end" }), 8 },
  { "the lines around a long block changed", on(3, 16), with(17, 18, { "x", "y" }, with(1, 2, { "z" })), 2 },
  { "it is changed, and an equal line is near", on(5, 5), with(5, 5, { "    return false" }), 5, last = 5 },
  { "it is gone, and an equal line is near", on(5, 5), with(5, 5, {}), 5, last = 5 },
  { "it is gone and so is all around it", on(13, 13), with(10, 18, { "return M" }), 5, last = 5 },
  { "the only such lines are gone", on(15, 15), with(15, 15, {}), 15, last = 15 },
  { "the only such lines are gone and written elsewhere", on(15, 15), with(1, 0, { "return list[size]" }, with(15, 15, {})), 16, last = 16 },
  { "it became more lines", on(15, 15), with(15, 15, new(3)), 15, last = 17 },
  { "it became fewer lines", on(12, 14), with(12, 14, new(1)), 12, last = 12 },
  { "part of it changed", on(12, 14), with(13, 13, new(1)), 12, last = 14 },
  { "the first line changed", on(1, 1), with(1, 1, { "local N = {}" }), 1, last = 1 },
  { "the last line is gone", on(18, 18), with(18, 18, {}), 17, last = 17 },
  { "the file is empty", on(5, 5), { "" }, 1, last = 1 },
  { "there is no file", on(5, 6), {}, 5, last = 6 },
  { "the hint is past the end", on(5, 5), FILE, 5, hint = 400 }
}

for _, case in ipairs(cases) do
  local what, anchor, lines, first = case[1], case[2], case[3], case[4]
  t.test("a comment is placed when " .. what, function ()
    local place = anchors.locate(anchor, anchors.text(lines), case.hint or anchor.lnum)
    t.eq(place, {
      kind = case.last and "outdated" or "found",
      lnum = first,
      last = case.last or first + #anchor.code - 1
    })
  end)
end

--- Blocks that are the same but for their first line.
local ITEMS = {}
for _, name in ipairs({ "alpha", "bravo", "charlie", "delta", "echo" }) do
  vim.list_extend(ITEMS, { "- name: " .. name, "  enabled: true", "  retries: 3", "  tags:", "    - a", "" })
end

---@param item  integer
---@param items string[]
---@return agent.review.Lines on the retries of an item
local function on_retries(item, items)
  local lnum = 6 * item - 3
  return { kind = "lines", lnum = lnum, code = { items[lnum] }, around = anchors.around(anchors.text(items), lnum, 1) }
end

t.test("a comment on a deleted block isn't on the equal line of the next one", function ()
  local place = anchors.locate(on_retries(3, ITEMS), anchors.text(with(13, 18, {}, ITEMS)), 15)
  t.eq(place.kind, "outdated")
end)

t.test("a comment is on one of several copies only when it is where it was", function ()
  local same = vim.list_extend(vim.list_slice(ITEMS), vim.list_extend(vim.list_slice(ITEMS), ITEMS))
  local anchor, text = on_retries(8, same), anchors.text(same)
  t.eq({ anchors.locate(anchor, text, 45) }, { { kind = "found", lnum = 45, last = 45 }, true })
  t.eq({ anchors.locate(anchor, text, 44) }, { { kind = "outdated", lnum = 45, last = 45 }, false })
end)

--- The items with the names `names`.
---@param names string[]
---@return string[]
local function items(names)
  local out = {}
  for _, name in ipairs(names) do
    vim.list_extend(out, { "- name: " .. name, "  enabled: true", "  retries: 3", "  tags:", "    - a", "" })
  end
  return out
end

t.test("a comment on a line with equal ones is found next to new lines", function ()
  local anchor = on_retries(3, ITEMS)
  t.eq({ anchors.locate(anchor, anchors.text(with(15, 14, new(10), ITEMS)), 25) }, { { kind = "found", lnum = 25, last = 25 }, true })
  t.eq({ anchors.locate(anchor, anchors.text(with(16, 15, new(10), ITEMS)), 15) }, { { kind = "found", lnum = 15, last = 15 }, true })
  t.eq(anchors.locate(anchor, anchors.text(with(15, 14, new(11), ITEMS)), 26).kind, "outdated")
  t.eq(anchors.locate(anchor, anchors.text(with(16, 15, new(10), with(14, 14, new(1), ITEMS))), 15).kind, "outdated")
end)

t.test("a comment on a line with equal ones is found when a long line beside it changed", function ()
  local lines = with(14, 14, { "  enabled: false # until the new queue takes over from the old one" }, ITEMS)
  t.eq(anchors.locate(on_retries(3, lines), anchors.text(ITEMS), 15), { kind = "found", lnum = 15, last = 15 })
end)

t.test("new lines beside one of several copies leave a comment outdated", function ()
  local names = { "alpha", "bravo", "charlie", "alpha", "bravo", "charlie", "alpha", "bravo", "charlie" }
  local lines = items(names)
  local now = with(33, 32, new(2), with(15, 14, new(2), lines))
  t.eq(anchors.locate(on_retries(3, lines), anchors.text(now), 17).kind, "outdated")
end)

for _, case in ipairs({
  { "above them", with(1, 0, new(4)), { { 1, 5 }, { 18, 22 } } },
  { "between them", with(9, 8, new(4)), { { 8, 8 }, { 9, 13 } } },
  { "where some were deleted", with(3, 9, {}), { { 2, 2 }, { 3, 3 }, { 9, 3 }, { 10, 3 } } },
  { "where some changed", with(10, 13, new(6)), { { 9, 9 }, { 10, 10 }, { 13, 15 }, { 14, 16 } } },
  { "in code that is indented anew", with(1, 0, new(4), indented(FILE)), { { 1, 5 }, { 18, 22 } } }
}) do
  local what, now, moves = case[1], case[2], case[3]
  t.test("lines are followed when there are new ones " .. what, function ()
    local follow = anchors.follow(FILE, now)
    for _, move in ipairs(moves) do t.eq({ move[1], follow(move[1]) }, move) end
  end)
end

t.test("lines stay where they are when there is no file before or after", function ()
  t.eq({ anchors.follow(FILE, {})(5), anchors.follow({}, FILE)(5) }, { 5, 5 })
end)

t.test("a comment is only certain with the lines around it", function ()
  local anchor = on(7, 7)
  ---@param lines string[]
  ---@return boolean
  local function certain(lines) return (select(2, anchors.locate(anchor, anchors.text(lines), 7))) end
  t.eq(certain(FILE), true)
  t.eq(certain(with(1, 0, new(3))), true)
  t.eq(certain(with(7, 7, { "new 1", "  return list[1]", "new 2" })), false)
end)

t.test("the only copy of what had others when commented on isn't it", function ()
  local lines = { "x", "    return nil", "y" }
  t.eq(anchors.locate(on(5, 5), anchors.text(lines), 5), { kind = "outdated", lnum = 2, last = 2 })
end)

t.test("a comment saved without whether its code was alone needs the lines around it", function ()
  local anchor = on(7, 7)
  h.must(anchor.around, "nothing around it").alone = nil
  t.eq(anchors.locate(anchor, anchors.text({ "x", "  return list[1]", "y" }), 7), { kind = "outdated", lnum = 2, last = 2 })
  t.eq(anchors.locate(anchor, anchors.text(with(1, 0, new(2))), 7), { kind = "found", lnum = 9, last = 9 })
end)

t.test("a comment saved without the lines around it is found where it was, or guessed at the nearest equal ones", function ()
  ---@type agent.review.Lines
  local bare = { kind = "lines", lnum = 5, code = { "    return nil" } }
  t.eq({ anchors.locate(bare, anchors.text(FILE), 5) }, { { kind = "found", lnum = 5, last = 5 }, true })
  t.eq(anchors.locate(bare, anchors.text(with(1, 0, new(2))), 5), { kind = "outdated", lnum = 7, last = 7 })
  t.eq(anchors.locate(bare, anchors.text(FILE), 12), { kind = "outdated", lnum = 13, last = 13 })
  t.eq(anchors.locate(bare, anchors.text({ "x" }), 5), { kind = "outdated", lnum = 1, last = 1 })
end)

t.test("a comment saved without its lines stays where it is", function ()
  ---@type agent.review.Lines
  local bare = { kind = "lines", lnum = 40, code = {} }
  t.eq(anchors.locate(bare, anchors.text(FILE), 40), { kind = "found", lnum = 18, last = 18 })
end)

t.test("what tells lines from others ends with the file", function ()
  local text = anchors.text(FILE)
  t.eq(anchors.around(text, 2, 1), { before = { FILE[1] }, after = vim.list_slice(FILE, 3, 7) })
  t.eq(anchors.around(text, 17, 2), { before = vim.list_slice(FILE, 12, 16), after = {}, alone = true })
end)
