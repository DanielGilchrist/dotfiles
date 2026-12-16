local t = require("t")
local h = require("helpers")
local hunks = require("agent.generate.hunks")
local generate = require("agent.generate")

local A = { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return a" }

---@param buf integer
---@return string[]
local function kinds(buf)
  return vim.tbl_map(function (p) return p.hunk.kind end, hunks.pending(buf))
end

---@return string[] the log of the current buffer's last run
local function log_lines()
  local origin = vim.api.nvim_get_current_win()
  generate.show_log()
  local lines = h.lines(vim.api.nvim_get_current_buf())
  vim.cmd.close()
  vim.api.nvim_set_current_win(origin)
  return lines
end

---@param lines string[]
---@param text  string
---@return boolean
local function has(lines, text)
  return vim.tbl_contains(lines, text)
end

t.test("replace lines exactly over the selection replaces it", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "merge", "@@ replace lines 2-3 # merge x and c\nlocal xc = 4\n")
  t.eq(h.lines(a), { "local a = 1", "local xc = 4", "local d = 4", "return a" })
  t.eq(kinds(a), { "lines" })
  t.ok(has(log_lines(), "- ✓ lines 2-3 → selection"), "the step doesn't say where it landed")
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

t.test("replace lines within the selection replaces all of it", function ()
  local a = h.open("a.lua", A)
  h.select(2, 4)
  h.run("generate", "fold", "@@ replace lines 3-3 # fold into one\nlocal q = 0\n")
  t.eq(h.lines(a), { "local a = 1", "local q = 0", "return a" })
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

t.test("replace lines reaching past the selection replaces both", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "merge", "@@ replace lines 3-4 # merge c and d\nlocal cd = 7\n")
  t.eq(h.lines(a), { "local a = 1", "local cd = 7", "return a" })
  t.eq(kinds(a), { "lines" })
  h.cursor(2)
  hunks.decline(a)
  t.eq(h.lines(a), A)
  t.eq(#hunks.all(), 0)
end)

t.test("an empty selection block deletes the selection", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "drop", "@@ selection # moved elsewhere\n")
  t.eq(h.lines(a), { "local a = 1", "local d = 4", "return a" })
  t.eq(kinds(a), { "deletion" })
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

t.test("an empty replace over the selection deletes it", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "drop", "@@ replace lines 2-3 # moved elsewhere\n@@ after line 5 # moved here\nlocal x = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local d = 4", "return a", "local x = 1" })
  t.eq(kinds(a), { "deletion", "lines" })
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

t.test("a second block on the selection is rejected", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "two", "@@ selection # one\nlocal s = 1\n@@ replace lines 3-4 # two\nlocal u = 2\n")
  t.eq(h.lines(a), { "local a = 1", "local s = 1", "local d = 4", "return a" })
  t.ok(has(log_lines(), "- ✗ lines 3-4: lines 3-4 overlap the selection, which an earlier block already replaced"),
    "no failed step naming why")
end)

t.test("follow-up on a hunk moving its code to a new file removes it", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "struct", "@@ replace lines 2-3 # add the struct\nlocal S = {}\nS.n = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local S = {}", "S.n = 1", "local d = 4", "return a" })
  h.cursor(3)
  h.run("follow_up", "move the struct into its own file", table.concat({
    "@@ selection # moved to s.lua",
    "@@ after line 1 # load it",
    "local S = require('s')",
    "@@ new file s.lua # the struct",
    "local S = {}",
    "S.n = 1",
    "return S",
    ""
  }, "\n"))
  t.ok(h.sent[#h.sent]:find("are the code this task reworks", 1, true), "the follow-up doesn't name its target")
  t.eq(h.lines(a), { "local a = 1", "local S = require('s')", "local d = 4", "return a" })
  t.eq(h.lines(vim.fn.bufnr("s.lua")), { "local S = {}", "S.n = 1", "return S" })
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

t.test("the system prompt makes the selection the target and asks for existing calls", function ()
  h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "x", "@@ selection # x\ny")
  local argv = h.argv[#h.argv]
  local system = argv[assert(vim.fn.index(argv, "--system-prompt")) + 2]
  t.ok(system:find("The selected lines are the main target: replace them with one `@@ selection` block", 1, true),
    "selection rule missing")
  t.ok(system:find("Never use `replace lines` for lines inside <selection>", 1, true), "replace rule missing")
  t.ok(system:find("must already exist (check with Grep or Read) or be defined in another block", 1, true),
    "must-exist rule missing")
end)

t.test("a cursor run's system prompt has no selection rule", function ()
  h.open("a.lua", A)
  h.run("generate", "x", "@@ cursor # x\ny")
  local argv = h.argv[#h.argv]
  local system = argv[assert(vim.fn.index(argv, "--system-prompt")) + 2]
  t.ok(not system:find("main target", 1, true), "selection rule on a cursor run")
  t.ok(system:find("must already exist", 1, true), "must-exist rule missing")
end)

t.test("the log holds the raw reply, tool calls and failed steps", function ()
  h.file("b.lua", { "return 2" })
  h.open("a.lua", A)
  h.run("generate", "x", {
    text = "@@ replace lines two # nope\nlocal q = 1\n@@ replace lines 2-2 # rename\nlocal y = 1\n",
    tools = { { name = "Read", input = { file_path = vim.fs.joinpath(vim.fn.getcwd(), "b.lua") } } }
  })
  local lines = log_lines()
  t.eq(lines[1], "# claude · a.lua · ok")
  t.ok(has(lines, "> x"), "ask missing")
  t.ok(has(lines, "- ✓ read b.lua"), "tool step missing")
  t.ok(has(lines, "- ✗ unreadable header: @@ replace lines two # nope"), "failed step missing")
  t.ok(has(lines, "» read b.lua"), "tool line missing from the reply")
  t.ok(has(lines, "@@ replace lines two # nope"), "raw header missing")
  t.ok(has(lines, "local q = 1"), "rejected block's text missing")
  t.ok(has(lines, "@@ replace lines 2-2 # rename"), "second header missing")
end)

t.test("a buffer with no run shows the latest log from anywhere", function ()
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # rename\nlocal y = 1\n")
  h.open("c.lua", { "return 3" })
  local lines = log_lines()
  t.eq(lines[1], "# claude · a.lua · ok")
end)

t.test("a selection block after one that deleted the selection goes where it was", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "two", "@@ selection # drop\n@@ selection # again\nlocal z = 9\n")
  t.eq(h.lines(a), { "local a = 1", "local z = 9", "local d = 4", "return a" })
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

---@param buf    integer
---@param during fun()
---@param reply  string
local function run_editing(buf, during, reply)
  h.queue(reply)
  h.start("generate")
  vim.api.nvim_buf_call(buf, during)
  h.answer("x")
  h.await()
end

t.test("deleting the last selected line during the prompt shrinks the selection", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  run_editing(a, function () vim.api.nvim_buf_set_lines(a, 2, 3, false, {}) end, "@@ selection # y\nlocal y = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local d = 4", "return a" })
  hunks.decline_all(a)
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local d = 4", "return a" })
end)

t.test("deleting the selection's last lines at the end of the file shrinks it", function ()
  local a = h.open("a.lua", A)
  h.select(4, 5)
  run_editing(a, function () vim.api.nvim_buf_set_lines(a, 4, 5, false, {}) end, "@@ selection # y\nlocal y = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local c = 3", "local y = 1" })
end)

t.test("deleting all the selected lines during the prompt writes where they were", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  run_editing(a, function () vim.api.nvim_buf_set_lines(a, 1, 3, false, {}) end, "@@ selection # y\nlocal y = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local d = 4", "return a" })
end)

t.test("a selection deleted before sending is still shown as an empty selection", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  run_editing(a, function () vim.api.nvim_buf_set_lines(a, 1, 3, false, {}) end, "@@ selection # y\nlocal y = 1\n")
  local sent = h.sent[#h.sent]
  t.ok(sent:find("\n1\tlocal a = 1\n<selection>\n</selection>\n2\tlocal d = 4\n", 1, true), "empty selection missing")
  t.ok(sent:find("the empty <selection> marks where they were", 1, true), "deleted-selection note missing")
  t.ok(not sent:find("<cursor/>", 1, true), "a rewrite shouldn't show a cursor tag")
end)

t.test("a line joined onto a one-line selection keeps it a rewrite of that line", function ()
  local a = h.open("a.lua", A)
  h.select(2, 2)
  run_editing(a, function () vim.cmd("2join") end, "@@ selection # y\nlocal y = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local d = 4", "return a" })
  hunks.decline_all(a)
  t.eq(h.lines(a), { "local a = 1", "local x = 1 local c = 3", "local d = 4", "return a" })
end)

t.test("a line joined onto the last selected one keeps its text and stays out of the selection", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  run_editing(a, function () vim.cmd("3join") end, "@@ selection # y\nlocal y = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3 local d = 4", "return a" })
  hunks.decline_all(a)
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local c = 3 local d = 4", "return a" })
end)

t.test("after a selection line lands after what replaced the selection", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "x", "@@ selection # drop\n@@ selection # z\nlocal z = 9\n@@ after line 3 # q\nlocal q = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local z = 9", "local q = 1", "local d = 4", "return a" })
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

t.test("after a line an empty replace deleted lands where it was", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 3-4 # drop\n@@ after line 4 # q\nlocal q = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local q = 1", "return a" })
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

t.test("after a line a replace rewrote lands after the rewrite", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-3 # merge\nlocal xc = 4\nlocal xc2 = 5\n@@ after line 2 # q\nlocal q = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local xc = 4", "local xc2 = 5", "local q = 1", "local d = 4", "return a" })
end)

t.test("deleting the whole file then writing at the selection leaves no extra line", function ()
  local a = h.open("a.lua", A)
  h.select(1, 5)
  h.run("generate", "x", "@@ selection # drop\n@@ selection # z\nlocal z = 9\n")
  t.eq(h.lines(a), { "local z = 9" })
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
end)

t.test("a range over code written outside the selection says so", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "x", "@@ replace lines 4-4 # d\nlocal e = 5\n@@ replace lines 4-5 # again\nlocal f = 6\n")
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local c = 3", "local e = 5", "return a" })
  t.ok(has(log_lines(), "- ✗ lines 4-5: lines 4-5 overlap code this reply already wrote outside the selection"),
    "no failed step naming where")
end)

t.test("a selection block after the selection's lines were taken into a range says so", function ()
  h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "x", "@@ replace lines 3-4 # cd\nlocal cd = 7\n@@ replace lines 2-2 # x\nlocal y = 1\n")
  t.ok(has(log_lines(), "- ✗ lines 2-2: lines 2-2 overlap the selection, which an earlier block already replaced"),
    "no failed step naming the selection")
end)

for _, first in ipairs({ 1, 2 }) do
  t.test(("ranges next to a deleted selection decline back exactly, row %d first"):format(first), function ()
    local a = h.open("a.lua", A)
    h.select(2, 3)
    h.run("generate", "x", "@@ replace lines 1-1 # w\nlocal w = 0\n@@ selection # drop\n@@ replace lines 4-4 # v\nlocal v = 0\n")
    t.eq(h.lines(a), { "local w = 0", "local v = 0", "return a" })
    h.cursor(first)
    hunks.decline(a)
    hunks.decline_all(a)
    t.eq(h.lines(a), A)
  end)
end

t.test("declining a range that deleted the selection and a line above it restores both", function ()
  local a = h.open("a.lua", A)
  h.select(2, 3)
  h.run("generate", "x", "@@ replace lines 1-2 # drop\n")
  t.eq(h.lines(a), { "local d = 4", "return a" })
  h.cursor(1)
  hunks.decline(a)
  t.eq(h.lines(a), A)
end)
