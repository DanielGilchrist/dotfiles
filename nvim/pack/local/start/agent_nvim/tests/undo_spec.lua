--- Where hunks are after undo, redo and edits that move or replace their
--- lines: declining always gives back what was there, and never saves less.
local t = require("t")
local h = require("helpers")
local hunks = require("agent.generate.hunks")

local A = { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return a" }
local X_REWRITTEN = { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" }

local REWRITE_X = "@@ replace lines 2-2 # one\nlocal y = 1\n"
local REWRITE_X_AND_C = "@@ replace lines 2-3 # two\nlocal z = 1\nlocal zz = 2\nlocal zzz = 3\n"
local DROP_C = "@@ replace lines 3-3 # drop c\n"

---@param buf integer
---@return string[]
local function on_disk(buf)
  return vim.fn.readfile(vim.api.nvim_buf_get_name(buf))
end

---@return string[]
local function messages()
  return vim.tbl_map(function (n) return n.msg end, h.notified)
end

---@param buf integer
---@return string[] notes of each pending hunk
local function pending(buf)
  return vim.tbl_map(function (p) return table.concat(p.notes, "+") end, hunks.pending(buf))
end

---@param buf integer
---@return [integer, integer][] rows of each pending hunk
local function rows(buf)
  return vim.tbl_map(function (p) return { p.first, p.stop } end, hunks.pending(buf))
end

local function break_undo()
  vim.cmd("let &l:undolevels = &l:undolevels")
end

---@param replies string[] one per run
---@return integer buf
local function runs(replies)
  local a = h.open("a.lua", A)
  for _, reply in ipairs(replies) do
    h.cursor(1)
    break_undo()
    h.run("generate", "x", reply)
  end
  break_undo()
  return a
end

---@param buf   integer
---@param first integer
---@param stop  integer
---@param lines string[]
local function user_edits(buf, first, stop, lines)
  break_undo()
  vim.api.nvim_buf_set_lines(buf, first, stop, false, lines)
  break_undo()
end

--- Declines everything and checks it left the file as the user had it.
---@param buf  integer
---@param want string[]
local function declines_to(buf, want)
  hunks.decline_all()
  t.eq({ h.lines(buf), on_disk(buf), #hunks.all() }, { want, want, 0 })
end

t.test("undoing a run gives back the hunk it rewrote, and redo the merged one", function ()
  local a = runs({ REWRITE_X, REWRITE_X_AND_C })
  t.eq(pending(a), { "one+two" })
  vim.cmd("silent undo")
  t.eq({ h.lines(a), pending(a) }, { X_REWRITTEN, { "one" } })
  vim.cmd("silent redo")
  t.eq(pending(a), { "one+two" })
  vim.cmd("silent undo")
  declines_to(a, A)
end)

t.test("undoing a run that deleted lines beside a pending hunk gives that hunk back", function ()
  local a = runs({ REWRITE_X, DROP_C })
  t.eq(pending(a), { "one+drop c" })
  vim.cmd("silent undo")
  t.eq({ h.lines(a), pending(a) }, { X_REWRITTEN, { "one" } })
  declines_to(a, A)
end)

t.test("undoing a run that wrote into an empty row gives back the hunk that row was in", function ()
  local a = runs({ "@@ replace lines 2-2 # one\n\n\n" })
  local first = h.lines(a)
  h.cursor(2)
  h.run("generate", "x", "@@ cursor # two\nlocal y = 1\n")
  t.eq(pending(a), { "one+two" })
  vim.cmd("silent undo")
  t.eq({ h.lines(a), pending(a) }, { first, { "one" } })
  declines_to(a, A)
end)

t.test("each undo past three merging runs gives back the hunk before it", function ()
  local a = runs({ REWRITE_X, REWRITE_X_AND_C, "@@ replace lines 4-5 # three\nlocal w = 1\n" })
  t.eq(pending(a), { "one+two+three" })
  vim.cmd("silent undo")
  t.eq(pending(a), { "one+two" })
  vim.cmd("silent undo")
  t.eq(pending(a), { "one" })
  vim.cmd("silent undo")
  t.eq({ pending(a), h.lines(a) }, { {}, A })
  vim.cmd("silent redo | silent redo | silent redo")
  declines_to(a, A)
end)

t.test("typing after undoing a merging run keeps the hunk that came back", function ()
  local a = runs({ REWRITE_X, REWRITE_X_AND_C })
  vim.cmd("silent undo")
  user_edits(a, 4, 5, { "return 'mine'" })
  user_edits(a, 0, 0, { "-- mine" })
  declines_to(a, { "-- mine", "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return 'mine'" })
end)

t.test("a hunk undone before any event fires can't be declined", function ()
  local a = runs({ REWRITE_X })
  local hunk = h.must(hunks.pending(a)[1], "no pending hunk").hunk
  vim.cmd("silent undo")
  hunks.decline_hunk(hunk)
  hunks.accept_hunk(hunk)
  h.cursor(2)
  hunks.decline(a)
  t.eq({ h.lines(a), on_disk(a) }, { A, A })
  t.eq(messages(), { "no pending hunk under the cursor" })
end)

t.test("an undo and redo with no event between them keep the hunk on its text", function ()
  local a = runs({ REWRITE_X_AND_C })
  vim.cmd("silent undo | silent redo")
  local p = h.must(hunks.pending(a)[1], "no pending hunk")
  t.eq({ p.first, p.stop }, { 1, 4 })
  h.flush()
  local mark = h.must(h.marks(a)[1], "no mark")
  t.eq({ mark[2], mark[4].end_row }, { 1, 4 })
  declines_to(a, A)
end)

t.test("undoing a decline makes its hunk pending again, and one undo all of a decline-all", function ()
  local a = runs({ REWRITE_X, "@@ replace lines 4-4 # two\nlocal e = 4\n" })
  h.cursor(2)
  hunks.decline(a)
  vim.cmd("silent undo")
  t.eq(pending(a), { "one", "two" })
  break_undo()
  declines_to(a, A)
  vim.cmd("silent undo")
  t.eq(pending(a), { "one", "two" })
end)

t.test("an accepted hunk stays accepted through undo and redo", function ()
  local a = runs({ REWRITE_X })
  hunks.accept_all()
  vim.cmd("silent undo | silent redo")
  t.eq({ pending(a), h.lines(a) }, { {}, X_REWRITTEN })
end)

t.test("an accepted hunk stays accepted when its lines are moved apart", function ()
  local a = runs({ REWRITE_X, REWRITE_X_AND_C })
  hunks.accept_all()
  vim.cmd("2,3move 0")
  t.eq(pending(a), {})
end)

t.test("a hunk is found again where :earlier leads, and a run after it lands in the right rows", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("silent write")
  user_edits(a, 0, 0, { "-- mine" })
  vim.cmd("silent earlier 1f")
  t.eq({ pending(a), h.lines(a) }, { { "one" }, X_REWRITTEN })
  vim.cmd("silent earlier 1f")
  t.eq({ pending(a), h.lines(a) }, { {}, A })
  h.cursor(1)
  h.run("generate", "x", DROP_C)
  hunks.decline_all()
  t.eq({ h.lines(a), pending(a) }, { A, {} })
end)

t.test("undoing past a reload of the file leaves later hunks in the right rows", function ()
  local a = h.open("a.lua", A)
  user_edits(a, 0, 0, { "-- mine" })
  vim.cmd("edit!")
  h.run("generate", "x", REWRITE_X)
  break_undo()
  vim.cmd("silent undo | silent undo")
  t.eq(h.lines(a)[1], "-- mine")
  h.run("generate", "x", "@@ replace lines 6-6 # last\nreturn b\n")
  hunks.decline_all()
  t.eq(h.lines(a), { "-- mine", unpack(A) })
end)

t.test("undoing only the end of a deletion, after typing while it was written, leaves a hunk over its empty row", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", DROP_C, 7)
  t.eq(h.lines(a)[3], "", "the block isn't open yet")
  user_edits(a, 4, 5, { "return 'mine'" })
  h.resume()
  t.eq(#h.lines(a), 4)
  vim.cmd("silent undo")
  t.eq(h.lines(a)[3], "")
  declines_to(a, { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return 'mine'" })
end)

t.test("a deletion undone in part gives back the hunk it joined", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", REWRITE_X)
  break_undo()
  h.run("generate", "x", DROP_C, 7)
  user_edits(a, 4, 5, { "return 'mine'" })
  h.resume()
  t.eq(pending(a), { "one+drop c" })
  vim.cmd("silent undo")
  t.eq(pending(a), { "one", "drop c" })
  declines_to(a, { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return 'mine'" })
end)

t.test("a deletion of the whole file is a hunk over the empty row left", function ()
  local a = runs({ "@@ replace lines 1-5 # all\n" })
  t.eq({ h.lines(a), pending(a) }, { { "" }, { "all" } })
  declines_to(a, A)
end)

t.test("deleting a hunk's lines leaves the one below on its own", function ()
  local a = runs({ "@@ after line 1 # add\nlocal b = 0\n@@ replace lines 2-2 # two\nlocal y = 1\n" })
  user_edits(a, 1, 2, {})
  t.eq(pending(a), { "two" })
  declines_to(a, A)
end)

t.test("two hunks whose lines were all deleted decline back in order", function ()
  local a = runs({ "@@ replace lines 2-2 # two\nlocal y = 1\n@@ replace lines 3-3 # three\nlocal z = 1\n" })
  user_edits(a, 1, 3, {})
  t.eq(pending(a), { "two", "three" })
  h.cursor(2)
  hunks.decline(a)
  declines_to(a, A)
end)

t.test("declining everything in a file of only claude's lines and deleted ones adds no empty line", function ()
  local a = runs({ "@@ after line 0 # add\nlocal b = 0\n@@ replace lines 1-5 # all\nlocal z = 1\n" })
  user_edits(a, 1, 2, {})
  t.eq({ h.lines(a), pending(a) }, { { "local b = 0" }, { "add", "all" } })
  declines_to(a, A)
end)

local TWO = "@@ replace lines 2-2 # two\nlocal y = 1\n@@ replace lines 4-4 # four\nlocal e = 4\n"

---@param buf     integer
---@param replace fun(lines: string[]): string[]
local function format_on_save(buf, replace)
  vim.api.nvim_create_autocmd("BufWritePre", { buffer = buf, callback = function ()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, replace(h.lines(buf)))
  end })
  vim.cmd("silent write")
end

t.test("a formatter replacing every line with the same text on save leaves hunks where they are", function ()
  local a = runs({ TWO, DROP_C })
  format_on_save(a, function (lines) return lines end)
  t.eq(#hunks.pending(a), 1)
  h.flush()
  t.eq(#h.marks(a), 1)
  declines_to(a, A)
end)

t.test("a formatter's own changes around hunks are kept, and the ones inside them declined", function ()
  local a = runs({ TWO })
  format_on_save(a, function (lines)
    local out = { "-- header" }
    for _, line in ipairs(lines) do
      if line == "local y = 1" then vim.list_extend(out, { "local y =", "  1" }) else table.insert(out, "  " .. line) end
    end
    return out
  end)
  t.eq(pending(a), { "two", "four" })
  hunks.decline_all()
  local kept = vim.tbl_map(vim.trim, h.lines(a))
  t.eq(vim.list_slice(kept, #kept - 4), A)
end)

t.test("joining a hunk's line with the next one keeps that one for a decline", function ()
  local a = runs({ REWRITE_X })
  h.cursor(2)
  vim.cmd("normal! J")
  t.eq(h.lines(a), { "local a = 1", "local y = 1 local c = 3", "local d = 4", "return a" })
  declines_to(a, A)
end)

t.test("deleting lines on both sides of a hunk's edge leaves what is left of it", function ()
  local a = runs({ REWRITE_X_AND_C })
  user_edits(a, 0, 2, {})
  t.eq(h.lines(a), { "local zz = 2", "local zzz = 3", "local d = 4", "return a" })
  declines_to(a, { "local x = 1", "local c = 3", "local d = 4", "return a" })
end)

t.test("moving lines past a hunk leaves it on its own", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("5move 0")
  t.eq(h.lines(a), { "return a", "local a = 1", "local y = 1", "local c = 3", "local d = 4" })
  declines_to(a, { "return a", "local a = 1", "local x = 1", "local c = 3", "local d = 4" })
end)

t.test("a hunk's line moved out of it stays in it, with what it was moved past", function ()
  local a = runs({ "@@ after line 1 # add\nlocal b = 0\n" })
  vim.cmd("2move 3")
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local b = 0", "local c = 3", "local d = 4", "return a" })
  t.eq(pending(a), { "add" })
  declines_to(a, A)
end)

t.test("a formatter sorting a hunk's line to another place on save leaves it pending", function ()
  local a = runs({ "@@ after line 4 # add\nlocal b = 0\n" })
  format_on_save(a, function (lines)
    table.sort(lines)
    return lines
  end)
  t.eq(h.lines(a), { "local a = 1", "local b = 0", "local c = 3", "local d = 4", "local x = 1", "return a" })
  t.eq(pending(a), { "add" })
  declines_to(a, { "local a = 1", "local c = 3", "local d = 4", "local x = 1", "return a" })
end)

t.test("moving a line of a hunk out from among the user's own keeps those", function ()
  local a = runs({ REWRITE_X_AND_C })
  vim.cmd("2,3move 0")
  t.eq(h.lines(a), { "local z = 1", "local zz = 2", "local a = 1", "local zzz = 3", "local d = 4", "return a" })
  declines_to(a, A)
end)

t.test("a deletion with rows of its hunk left stays apart from the hunk above", function ()
  local a = runs({ REWRITE_X, "@@ replace lines 3-3 # two\nlocal z = 1\nlocal zz = 2\n", "@@ replace lines 4-4 # drop zz\n" })
  t.eq(pending(a), { "one", "two+drop zz" })
  declines_to(a, A)
end)

t.test("a deletion doesn't join a hunk another reply is still writing beside it", function ()
  local a = h.open("a.lua", A)
  local dropped = h.must(hunks.change(a, 2, 1, "found", "drop c", function ()
    vim.api.nvim_buf_set_lines(a, 2, 3, false, { "" })
  end), "refused")
  local added = h.must(hunks.change(a, 3, 0, "found", "add", function ()
    vim.api.nvim_buf_set_lines(a, 3, 3, false, { "local b = 0" })
  end), "refused")
  hunks.settle_removed(dropped, function () vim.api.nvim_buf_set_lines(a, 2, 3, false, {}) end)
  t.eq({ pending(a), added.state }, { { "drop c" }, "writing" })
  hunks.settle(added)
  t.eq(pending(a), { "drop c", "add" })
  declines_to(a, A)
end)

t.test("deleting the empty row of a deletion still being written loses no line of the user's", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", DROP_C, 7)
  t.eq(h.lines(a)[3], "")
  user_edits(a, 2, 3, {})
  h.resume()
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local d = 4", "return a" })
  declines_to(a, A)
end)

t.test("a buffer whose hunks are all undone isn't saved by an accept-all", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("silent undo")
  user_edits(a, 0, 1, { "-- mine" })
  local b = h.open("b.lua", A)
  h.run("generate", "x", REWRITE_X)
  hunks.accept_all()
  t.eq({ on_disk(a), on_disk(b) }, { A, X_REWRITTEN })
end)

t.test("a hunk undone by :earlier to another branch of the undo tree isn't there", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("silent undo")
  h.run("generate", "x", DROP_C)
  break_undo()
  vim.cmd("silent earlier 1f")
  t.eq({ h.lines(a), pending(a) }, { A, {} })
  h.run("generate", "x", "@@ replace lines 5-5 # last\nreturn b\n")
  declines_to(a, A)
end)

t.test("going back past a reload of the file in one step takes the hunks after it away", function ()
  local a = h.open("a.lua", A)
  user_edits(a, 0, 1, { "-- mine" })
  vim.cmd("edit!")
  h.run("generate", "x", REWRITE_X)
  break_undo()
  vim.cmd("silent undo 1")
  t.eq({ h.lines(a), pending(a) }, { { "-- mine", unpack(A, 2) }, {} })
end)

t.test("a hunk after undoing past a reload takes in the text that brought back", function ()
  local a = h.open("a.lua", A)
  user_edits(a, 0, 1, { "-- mine" })
  vim.cmd("edit!")
  h.run("generate", "x", REWRITE_X)
  break_undo()
  vim.cmd("silent undo | silent undo")
  h.run("generate", "x", REWRITE_X)
  user_edits(a, 0, 2, { "one", "two", "three" })
  hunks.decline_all()
  t.eq(h.lines(a), { "-- mine", unpack(A, 2) })
end)

t.test("moving lines above a hunk just written loses none of them", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 1-1 # one\nlocal z = 1\n")
  vim.cmd("2,3move 0")
  t.eq(h.lines(a), { "local x = 1", "local c = 3", "local z = 1", "local d = 4", "return a" })
  declines_to(a, A)
end)

t.test("a substitution over the whole file is kept outside of hunks", function ()
  local a = runs({ REWRITE_X })
  vim.api.nvim_buf_set_lines(a, 0, -1, false, vim.tbl_map(function (l) return (l:gsub("local", "const")) end, h.lines(a)))
  declines_to(a, { "const a = 1", "local x = 1", "const c = 3", "const d = 4", "return a" })
end)

t.test("a substitution that makes lines alike leaves each hunk and line where it is", function ()
  local a = h.open("a.lua", { "one", "\tax", "a", "four" })
  h.run("generate", "x", "@@ replace lines 1-1 # one\nb\n")
  break_undo()
  vim.cmd("silent %s/[ab]$/&x/e")
  t.eq(h.lines(a), { "bx", "\tax", "ax", "four" })
  declines_to(a, { "one", "\tax", "ax", "four" })
end)

t.test("rewriting lines around a hunk still being written keeps it the one claude writes into", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", REWRITE_X .. "local yy = 2\n", 9)
  user_edits(a, 0, 2, { "one", "two", "three" })
  h.resume()
  t.eq({ pending(a), messages() }, { { "one" }, {} })
  declines_to(a, A)
end)

local GONE = ": where it was being written is gone, so the rest was left out"

t.test("claude's text goes nowhere once the user replaced the row it was going on", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\nlocal z = 2\n@@ replace lines 5-5 # last\nreturn b\n", 9)
  t.eq(h.lines(a)[3], "local ")
  user_edits(a, 1, 4, { "mine 1", "mine 2" })
  h.resume()
  t.eq({ h.lines(a), pending(a) }, { { "local a = 1", "mine 1", "mine 2", "local d = 4", "return b" }, { "one", "last" } })
  t.eq(messages(), { "✗ lines 2-2" .. GONE })
  declines_to(a, A)
end)

t.test("a block at the end of the file ends when the row it was going on is deleted", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 5-5 # last\nlocal y = 1\nlocal z = 2\n", 9)
  t.eq(h.lines(a)[6], "local")
  user_edits(a, 5, 6, {})
  h.resume()
  t.eq({ h.lines(a)[5], #h.lines(a), pending(a) }, { "local y = 1", 5, { "last" } })
  t.eq(messages(), { "✗ lines 5-5" .. GONE })
  declines_to(a, A)
end)

t.test("undoing while a block streams ends the block, and a redo gives back what was written", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\nlocal z = 2\n", 9)
  local written = h.lines(a)
  vim.cmd("silent undo")
  h.resume()
  t.eq({ h.lines(a), pending(a), messages() }, { A, {}, { "✗ lines 2-2" .. GONE } })
  vim.cmd("silent redo")
  t.eq({ h.lines(a), pending(a) }, { written, { "one" } })
  declines_to(a, A)
end)

t.test("a block after one undone before its first word goes below the line that came back", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # one on\nlocal y = 1\n@@ after line 2 # two\nlocal z = 2\n", 6)
  t.eq(h.lines(a)[2], "")
  vim.cmd("silent undo")
  h.resume()
  t.eq({ h.lines(a), pending(a) }, { { "local a = 1", "local x = 1", "local z = 2", "local c = 3", "local d = 4", "return a" }, { "two" } })
end)

t.test("what the user typed into the empty row of a deletion being written stays", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", DROP_C, 7)
  user_edits(a, 2, 3, { "mine" })
  h.resume()
  t.eq({ h.lines(a)[3], pending(a) }, { "mine", { "drop c" } })
  declines_to(a, A)
end)

t.test("deleting the empty row of a deletion being written keeps the user's empty line below", function ()
  local a = h.open("a.lua", { "one", "two", "", "four" })
  h.run("generate", "x", "@@ replace lines 2-2 # drop\n", 6)
  t.eq(h.lines(a), { "one", "", "", "four" })
  user_edits(a, 1, 2, {})
  h.resume()
  t.eq(h.lines(a), { "one", "", "four" })
  declines_to(a, { "one", "two", "", "four" })
end)

for _, c in ipairs({
  { dest = "after line 3", err = "after line 3: line 3 isn't in a.lua" },
  { dest = "after line 5", err = "after line 5: line 5 isn't in a.lua" },
  { dest = "replace lines 3-3", err = "lines 3-3: lines 3-3 aren't all in a.lua" },
  { dest = "replace lines 2-3", err = "lines 2-3: lines 2-3 aren't all in a.lua" },
  { dest = "replace lines 5-5", err = "lines 5-5: lines 5-5 aren't all in a.lua" }
}) do
  t.test(("@@ %s is refused once its line was deleted, rather than put at the next one"):format(c.dest), function ()
    local a = h.open("a.lua", A)
    h.run("generate", "x", ("@@ %s # late\nlocal b = 0\n"):format(c.dest), 1)
    local row = c.dest:find("5") and 4 or 2
    user_edits(a, row, row + 1, {})
    local left = h.lines(a)
    h.resume()
    t.eq({ h.lines(a), messages() }, { left, { "✗ " .. c.err } })
  end)
end

t.test("a block for a line whose deletion was undone goes below it", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ after line 3 # late\nlocal b = 0\n", 1)
  user_edits(a, 2, 3, {})
  vim.cmd("silent undo")
  h.resume()
  t.eq({ h.lines(a)[4], messages() }, { "local b = 0", {} })
end)

t.test("a block goes below a line an earlier block of the reply deleted or wrote over", function ()
  local a = h.open("a.lua", { "one", "two", "  ", "four" })
  h.cursor(3)
  h.run("generate", "x", "@@ replace lines 2-2 # drop\n@@ after line 2 # a\nA\n@@ cursor # b\nB\n@@ after line 3 # c\nC\n")
  t.eq({ h.lines(a), messages() }, { { "one", "A", "B", "C", "four" }, {} })
end)

t.test("a block below one whose last lines were deleted goes at the end and is declined with it", function ()
  local a = h.open("a.lua", A)
  local first = "@@ replace lines 4-5 # one\nlocal y = 1\nlocal z = 2\n"
  h.run("generate", "x", first .. "@@ after line 5 # two\nlocal b = 0\n", math.ceil(#first / 5))
  user_edits(a, 4, 5, {})
  h.resume()
  t.eq({ pending(a), rows(a), messages() }, { { "one", "two" }, { { 3, 4 }, { 4, 5 } }, {} })
  declines_to(a, A)
end)

t.test("a line opened above the cursor's while Claude thinks stays apart from the block", function ()
  local a = h.open("a.lua", { "one", "", "three" })
  h.cursor(2)
  h.run("generate", "x", "@@ cursor # add\nlocal b = 0\n", 1)
  user_edits(a, 1, 1, { "mine" })
  h.resume()
  t.eq(h.lines(a), { "one", "mine", "local b = 0", "three" })
end)

t.test("a hunk that couldn't be drawn can still be resolved", function ()
  local a = h.open("a.lua", A)
  local decor = require("agent.generate.decor")
  local draw, failed = decor.draw, false
  h.replace(decor, "draw", function (...)
    if failed then return draw(...) end
    failed = true
    error("no mark", 0)
  end)
  h.run("generate", "x", REWRITE_X)
  t.eq({ failed, pending(a) }, { true, { "one" } })
  declines_to(a, A)
end)

t.test("a block opened at an undo state that is gone by its first word is written all the same", function ()
  local a = h.open("a.lua", { "one", "", "three" })
  vim.bo[a].undolevels = 3
  user_edits(a, 0, 0, { "-- first" })
  h.cursor(3)
  local first = "@@ cursor # one row\n"
  h.run("generate", "x", first .. "local b = 0\n", math.ceil(#first / 5))
  for i = 1, 110 do user_edits(a, 0, 0, { "-- " .. i }) end
  h.resume()
  t.eq({ h.lines(a)[113], pending(a), messages() }, { "local b = 0", { "one row" }, {} })
end)

t.test("a block at the cursor goes at the end when the cursor's line was deleted from there", function ()
  local a = h.open("a.lua", A)
  h.cursor(5)
  h.run("generate", "x", "@@ cursor # add\nlocal b = 0\n", 1)
  user_edits(a, 3, 5, {})
  h.resume()
  t.eq({ #pending(a), messages() }, { 1, {} })
  hunks.decline_all()
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local c = 3" })
end)

for _, dest in ipairs({ "after line 5", "cursor" }) do
  t.test(("a second @@ %s block goes at the end once the first and the last lines were deleted"):format(dest), function ()
    local a = h.open("a.lua", A)
    h.cursor(5)
    local first = ("@@ %s # one\nlocal b = 0\n@@ %s"):format(dest, dest)
    h.run("generate", "x", first .. " # two\nlocal e = 0\n", math.ceil(#first / 5))
    user_edits(a, 3, -1, {})
    h.resume()
    t.eq({ h.lines(a)[4], #h.lines(a), messages() }, { "local e = 0", 4, {} })
  end)
end

--- A follow-up on a deletion, with the lines from row 2 deleted meanwhile.
---@param drop string
---@param row  integer 1-based, where the cursor finds the deletion
local function follow_up_deletion(drop, row)
  local a = h.open("a.lua", A)
  h.run("generate", "x", drop)
  h.cursor(row)
  h.run("follow_up", "x", "@@ cursor # add\nlocal b = 0\n", 1)
  user_edits(a, 2, -1, {})
  h.resume()
  t.eq({ h.lines(a), messages() }, { { "local a = 1", "local x = 1", "local b = 0" }, {} })
end

t.test("a follow-up on lines deleted from the end goes at the end once more of it is deleted", function ()
  follow_up_deletion("@@ replace lines 5-5 # drop\n", 4)
end)

t.test("a follow-up on deleted lines goes at the end once all below them are deleted", function ()
  follow_up_deletion(DROP_C, 3)
end)

for _, cmd in ipairs({ "normal! <<", "silent s/^//", "normal! 2<<" }) do
  t.test((":%s that changes nothing above a hunk leaves the hunk whole"):format(cmd), function ()
    local a = runs({ "@@ replace lines 3-4 # one\nlocal y = 1\nlocal yy = 2\n" })
    h.cursor(2)
    vim.cmd(cmd)
    declines_to(a, A)
  end)
end

t.test("typing over the empty line below a hunk leaves the hunk whole", function ()
  local a = h.open("a.lua", { "one", "", "three" })
  h.run("generate", "x", "@@ after line 1 # add\nlocal y = 1\nlocal z = 2\n")
  break_undo()
  h.cursor(4)
  vim.api.nvim_feedkeys("ccmine" .. vim.keycode("<Esc>"), "xn", false)
  declines_to(a, { "one", "mine", "three" })
end)

t.test("deleting characters across a hunk's edge keeps the user's line for a decline", function ()
  local a = runs({ REWRITE_X })
  h.cursor(2, 7)
  vim.cmd("normal! vjd")
  t.eq(h.lines(a)[2], "local y= 3")
  declines_to(a, A)
end)

--- Neovim counts one byte too few for a line added at the end of a file
--- without a last line break.
---@param buf integer
local function append_without_eol(buf)
  vim.bo[buf].endofline, vim.bo[buf].fixendofline = false, false
  break_undo()
  vim.fn.append(vim.api.nvim_buf_line_count(buf), "-- mine")
end

t.test("an edit nvim reports the wrong size of is undone and redone like any other", function ()
  local a = runs({ REWRITE_X })
  append_without_eol(a)
  vim.cmd("silent undo")
  t.eq(pending(a), { "one" })
  vim.cmd("silent redo")
  user_edits(a, 0, 0, { "-- first" })
  declines_to(a, { "-- first", "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return a", "-- mine" })
end)

--- What may come right after a filter.
---@type table<string, { act: fun(buf: integer), added?: string }>
local AFTER = {
  ["a decline"] = { act = function () end },
  ["a write"] = { act = function () vim.cmd("silent write") end },
  ["an edit in another undo state"] = { act = function (buf) user_edits(buf, 0, 0, { "-- first" }) end, added = "-- first" },
  ["an edit undone again"] = {
    act = function (buf)
      user_edits(buf, 0, 0, { "-- first" })
      vim.cmd("silent undo")
    end
  },
  ["undoing and redoing it"] = {
    act = function ()
      break_undo()
      vim.cmd("silent undo | silent redo")
    end
  }
}

for what, after in pairs(AFTER) do
  for _, range in ipairs({ "%", "1,4", "2,3", "3" }) do
    for _, eol in ipairs({ true, false }) do
      t.test((":%s!cat with %s after it leaves the hunk where it was, last line break %s"):format(range, what, eol), function ()
        local a = runs({ "@@ replace lines 2-3 # one\nlocal y = 1\nlocal z = 2\n" })
        vim.bo[a].endofline, vim.bo[a].fixendofline = eol, eol
        break_undo()
        vim.cmd(("silent %s!cat"):format(range))
        after.act(a)
        local above = after.added and { after.added } or {}
        t.eq(rows(a), { { 1 + #above, 3 + #above } })
        declines_to(a, vim.list_extend(above, A))
      end)
    end
  end
end

t.test("lines a filter sorted across a hunk's edge are all put back by a decline", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("silent 2,3!sort")
  t.eq(h.lines(a), { "local a = 1", "local c = 3", "local y = 1", "local d = 4", "return a" })
  declines_to(a, A)
end)

t.test("what the user types after deleting every line is theirs, and the deleted lines stay deleted", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("normal! ggdG")
  t.eq({ h.lines(a), rows(a) }, { { "" }, { { 0, 0 } } })
  vim.cmd("normal! imine")
  declines_to(a, { "local x = 1", "mine" })
end)

t.test("what the user types after deleting every line above a deletion goes above the lines it gives back", function ()
  local a = runs({ "@@ replace lines 5-5 # drop\n" })
  vim.cmd("normal! ggdG")
  vim.cmd("normal! imine")
  declines_to(a, { "mine", "return a" })
end)

t.test("deleting every line of a file Claude rewrote whole gives the file back on a decline", function ()
  local a = runs({ "@@ replace lines 1-5 # all\nlocal y = 1\nlocal z = 2\n" })
  vim.cmd("normal! ggdG")
  declines_to(a, A)
end)

local PUT_BACK = {
  ["pasting every line over itself"] = function () vim.cmd("silent normal! ggVGyggVGp") end,
  ["deleting every line and putting them back"] = function () vim.cmd("silent %delete | silent put | silent 1delete") end,
  ["a plugin emptying the buffer and filling it again"] = function ()
    local all = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, {})
    vim.api.nvim_buf_set_lines(0, 0, -1, false, all)
  end
}
for how, act in pairs(PUT_BACK) do
  t.test(how .. " leaves a hunk where it was", function ()
    local a = runs({ REWRITE_X })
    act()
    t.eq({ h.lines(a), rows(a) }, { X_REWRITTEN, { { 1, 2 } } })
    declines_to(a, A)
  end)
end

t.test("lines typed over the whole file in one go are the hunk's, as it replaced them all", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("normal! ggcGmine")
  t.eq({ h.lines(a), rows(a) }, { { "mine" }, { { 0, 1 } } })
  declines_to(a, A)
end)

t.test("a line like a hunk's, made by deleting below it, isn't taken for the hunk's once that is deleted too", function ()
  local a = h.open("a.lua", { "one", "two", "local 12", " y = 1", "last" })
  h.run("generate", "x", REWRITE_X)
  break_undo()
  h.cursor(3, 6)
  vim.cmd("normal! vj0d")
  break_undo()
  vim.api.nvim_buf_set_lines(a, 1, 2, false, {})
  t.eq(h.lines(a), { "one", "local y = 1", "last" })
  declines_to(a, { "one", "two", "local y = 1", "last" })
end)

t.test("a hunk that took in a line while it was written has its own lines back once that is undone", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # ones\nlocal y = 1\nlocal z = 2\n", 8)
  t.eq(h.lines(a)[2], "local y = 1")
  break_undo()
  h.cursor(2)
  vim.cmd("normal! J")
  break_undo()
  h.resume()
  break_undo()
  ---@return integer
  local function removed_shown()
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = a })
    return #h.must(h.must(h.marks(a)[1], "no mark")[4].virt_lines, "no removed lines")
  end
  vim.cmd("silent undo")
  t.eq(removed_shown(), 2)
  vim.cmd("silent undo")
  t.eq(removed_shown(), 1)
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" })
  declines_to(a, A)
end)

t.test("a hunk accepted before a redo of the run that took it in is what a decline gives back", function ()
  local a = runs({ REWRITE_X, REWRITE_X_AND_C })
  vim.cmd("silent undo")
  hunks.accept_all()
  vim.cmd("silent redo")
  declines_to(a, X_REWRITTEN)
end)

t.test("undo in a buffer that isn't the current one gives back the hunk it had", function ()
  local a = runs({ REWRITE_X, REWRITE_X_AND_C })
  h.open("b.lua", A)
  user_edits(0, 0, 1, { "-- mine" })
  vim.api.nvim_buf_call(a, function () vim.cmd("silent undo") end)
  t.eq({ h.lines(a), pending(a) }, { X_REWRITTEN, { "one" } })
  vim.api.nvim_buf_call(a, function () vim.cmd("silent redo") end)
  t.eq(pending(a), { "one+two" })
  declines_to(a, A)
end)

---@param buf   integer
---@param count integer
local function undo_all(buf, count)
  for i = 1, count do user_edits(buf, 0, 0, { "-- " .. i }) end
  for _ = 1, count do vim.cmd("silent! undo") end
end

t.test("undoing as far as undolevels goes leaves the hunks from before that, each time", function ()
  local a = h.open("a.lua", { "one", "", "three" })
  vim.bo[a].undolevels = 5
  h.cursor(2)
  h.run("generate", "x", "@@ cursor # add\nlocal b = 0\n")
  undo_all(a, 8)
  t.eq({ #h.lines(a), pending(a) }, { 5, { "add" } })
  for _ = 1, 8 do vim.cmd("silent! redo") end
  for _ = 1, 8 do vim.cmd("silent! undo") end
  t.eq({ #h.lines(a), pending(a) }, { 5, { "add" } })
  declines_to(a, { "-- 2", "-- 1", "one", "", "three" })
end)

t.test("undoing as far as undolevels goes, to where an earlier undo led, leaves the hunk there", function ()
  local a = runs({ REWRITE_X })
  vim.bo[a].undolevels = 5
  user_edits(a, 0, 0, { "-- mine" })
  vim.cmd("silent undo")
  undo_all(a, 6)
  t.eq({ h.lines(a), pending(a) }, { X_REWRITTEN, { "one" } })
end)

t.test("undoing as far as undolevels goes, to before a decline, leaves the hunk there", function ()
  local a = runs({ REWRITE_X, "@@ replace lines 4-4 # two\nlocal e = 4\n" })
  vim.bo[a].undolevels = 5
  h.cursor(2)
  hunks.decline(a)
  undo_all(a, 5)
  vim.cmd("silent undo")
  t.eq(pending(a), { "one", "two" })
end)

t.test("a hunk on another branch of the undo tree is there after states went out of it", function ()
  local a = runs({ REWRITE_X })
  local seq = vim.fn.changenr()
  vim.cmd("silent undo")
  for i = 1, 150 do user_edits(a, 0, 0, { "-- " .. i }) end
  vim.cmd("silent undo " .. seq)
  t.eq({ h.lines(a), pending(a) }, { X_REWRITTEN, { "one" } })
end)

t.test("undoing a substitution over many lines looks at the undo tree a few times, not once a line", function ()
  local a = runs({ REWRITE_X })
  vim.api.nvim_buf_set_lines(a, 5, 5, false, vim.fn["repeat"]({ "local a = 1" }, 100))
  break_undo()
  vim.cmd("silent %s/a/b/")
  local undotree, calls = vim.fn.undotree, 0
  ---@param buf? string | integer
  ---@return vim.fn.undotree.ret
  vim.fn.undotree = function (buf)
    calls = calls + 1
    return undotree(buf)
  end
  vim.cmd("silent undo")
  local found = pending(a)
  vim.fn.undotree = undotree
  t.eq({ found, calls < 5 }, { { "one" }, true })
end)

t.test("an edit in another buffer right after an undo in this one moves the hunk below it", function ()
  local b = h.open("b.lua", A)
  h.run("generate", "x", REWRITE_X)
  local a = h.open("a.lua", A)
  user_edits(a, 0, 0, { "-- mine" })
  vim.cmd("silent undo")
  vim.api.nvim_buf_set_lines(b, 0, 0, false, { "-- mine" })
  t.eq(rows(b), { { 2, 3 } })
  declines_to(b, { "-- mine", unpack(A) })
end)

t.test("an edit keeps the hunk it moved once a :read that failed after it is undone", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("silent 1delete")
  break_undo()
  vim.cmd("silent! read missing.txt | silent undo")
  t.eq({ h.lines(a), rows(a) }, { vim.list_slice(X_REWRITTEN, 2), { { 0, 1 } } })
  declines_to(a, vim.list_slice(A, 2))
end)

t.test("an edit undone before anything looks is there with the hunk it moved after a redo", function ()
  local a = runs({ REWRITE_X })
  vim.cmd("silent 1delete")
  vim.cmd("silent undo | silent redo")
  t.eq({ h.lines(a), rows(a) }, { vim.list_slice(X_REWRITTEN, 2), { { 0, 1 } } })
  declines_to(a, vim.list_slice(A, 2))
end)

t.test("a block pasted on a hunk's last line, at the end of the file, is all declined with it", function ()
  local a = runs({ "@@ replace lines 5-5 # last\nreturn b\n" })
  h.cursor(5)
  vim.api.nvim_put({ "x", "y" }, "b", false, false)
  t.eq({ h.lines(a)[6], rows(a) }, { "y", { { 4, 6 } } })
  declines_to(a, A)
end)

t.test("a run started where the buffer was opened leaves nothing there once undone", function ()
  local a = h.open("a.lua", { "one", "", "two" })
  h.cursor(2)
  h.run("generate", "x", "@@ cursor # fill it\nlocal y = 1\n", 4)
  t.eq({ #hunks.pending(a), h.lines(a)[2] }, { 0, "" })
  vim.api.nvim_buf_set_lines(a, 0, 0, false, { "-- mine" })
  vim.cmd("silent undo")
  t.eq({ vim.fn.changenr(), pending(a) }, { 0, {} })
  h.resume()
  t.eq({ h.lines(a), pending(a) }, { { "one", "local y = 1", "two" }, { "fill it" } })
  vim.cmd("silent undo")
  t.eq({ h.lines(a), pending(a) }, { { "one", "", "two" }, {} })
end)

t.test("edits in a buffer with hunks keep the last error message", function ()
  local a = runs({ REWRITE_X })
  vim.v.errmsg = "E1: mine"
  user_edits(a, 0, 0, { "-- mine" })
  vim.cmd("silent undo")
  t.eq(vim.v.errmsg, "E1: mine")
end)
