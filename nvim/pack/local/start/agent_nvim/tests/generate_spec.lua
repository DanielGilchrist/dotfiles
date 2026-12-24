local t = require("t")
local h = require("helpers")
local hunks = require("agent.generate.hunks")
local moved = require("agent.generate.moved")
local prompt = require("agent.generate.prompt")
local generate = require("agent.generate")

local A = { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return a" }
local B = { "print('hi')", "return 2" }
local HINT = "<leader>ay accept all · <leader>ax decline all · <leader>aY/aX this hunk"

---@param buf integer
---@return string[]
local function notes_of(buf)
  return vim.tbl_map(function (p) return table.concat(p.notes, " · ") end, hunks.pending(buf))
end

---@param buf integer
---@return tests.Extmark[]
local function changed_words(buf)
  return vim.tbl_filter(function (m) return m[4].hl_group == "AgentGenerateChanged" end, h.decor(buf))
end

---@param buf integer
---@return boolean
local function hinted(buf)
  for _, l in ipairs(h.labels(buf)) do
    if l:find(HINT, 1, true) then return true end
  end
  for _, l in ipairs(h.virt_lines(buf)) do
    if l:find(HINT, 1, true) then return true end
  end
  return false
end

local TWO_FILES = table.concat({
  "@@ replace lines 2-2 # rename x to y",
  "local y = 1",
  "@@ replace lines 1-1 of b.lua # greet politely",
  "print('hello there')",
  ""
}, "\n")

t.test("a run leaves hunks in two buffers, with notes", function ()
  h.file("b.lua", B)
  local a = h.open("a.lua", A)
  h.cursor(5)
  h.run("generate", "rename", TWO_FILES)
  local b = vim.fn.bufnr("b.lua")
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" })
  t.eq(h.lines(b), { "print('hello there')", "return 2" })
  t.eq(#hunks.all(), 2)
  t.eq(notes_of(a), { "rename x to y" })
  t.eq(notes_of(b), { "greet politely" })
  t.ok(not table.concat(h.lines(a), "\n"):find("#", 1, true), "note leaked into the buffer")
  t.eq(h.labels(a), { " rename x to y  " .. HINT }, "the cursor lands on the hunk")
  local qf = vim.tbl_map(function (i) return i.text end, vim.fn.getqflist())
  t.eq(qf, { "claude: lines 2-2 · rename x to y · pending", "claude: b.lua lines 1-1 · greet politely · pending" })
end)

t.test("decline restores one buffer and accept-all keeps the other", function ()
  h.file("b.lua", B)
  local a = h.open("a.lua", A)
  h.run("generate", "rename", TWO_FILES)
  local b = vim.fn.bufnr("b.lua")
  h.cursor(2)
  hunks.decline(a)
  t.eq(h.lines(a), A)
  hunks.accept_all()
  t.eq(h.lines(b), { "print('hello there')", "return 2" })
  t.eq(#hunks.all(), 0)
end)

t.test("decline-all restores exact contents", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "more", "@@ replace lines 1-1 # one\nlocal a = 10\n@@ replace lines 4-5 # two\nlocal d = 40\nreturn d\n")
  t.eq(#hunks.pending(a), 2)
  hunks.decline_all()
  t.eq(h.lines(a), A)
  t.eq(#hunks.all(), 0)
end)

t.test("a deletion next to a lines hunk", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "tidy", "@@ replace lines 2-2 # drop the unused local\n@@ replace lines 4-4 # rename d\nlocal e = 4\n")
  t.eq(h.lines(a), { "local a = 1", "local c = 3", "local e = 4", "return a" })
  local pending = hunks.pending(a)
  t.eq(vim.tbl_map(function (p) return p.kind end, pending), { "deletion", "lines" })
  t.ok(vim.tbl_contains(h.virt_lines(a), "local x = 1 drop the unused local"), "deletion note missing from its virt line")
  h.cursor(3)
  hunks.decline(a)
  t.eq(h.lines(a), { "local a = 1", "local c = 3", "local d = 4", "return a" })
  hunks.decline_all()
  t.eq(h.lines(a), A)
end)

t.test("undo drops the hunk", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "rename", "@@ replace lines 2-2 # rename\nlocal y = 1\n")
  t.eq(generate.statusline(), "±1")
  vim.cmd("silent undo")
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = a })
  t.eq(h.lines(a), A)
  t.eq(#hunks.all(), 0)
  t.eq(generate.statusline(), "")
  t.eq(h.decor(a), {})
end)

t.test("one changed word is highlighted on both sides", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "rename", "@@ replace lines 2-2 # rename\nlocal y = 1\n")
  local changed = changed_words(a)
  t.eq(#changed, 1)
  local word = h.must(changed[1], "no changed word")
  t.eq({ word[2], word[3], word[4].end_col }, { 1, 6, 7 })
  t.eq(h.first_virt_line(a), {
    { "local ", "AgentGenerateRemoved" },
    { "x", "AgentGenerateRemovedChanged" },
    { " = 1", "AgentGenerateRemoved" }
  })
end)

t.test("an added line keeps the whole-line highlight only", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "add", "@@ after line 1 # add b\nlocal b = 2\n")
  t.eq(#changed_words(a), 0)
end)

t.test("a replaced blank line gets no changed-word highlight", function ()
  local a = h.open("a.lua", { "local a = 1", "", "return a" })
  h.run("generate", "fill", "@@ replace lines 2-2 # fill the gap\nlocal b = 2\n")
  t.eq(h.lines(a), { "local a = 1", "local b = 2", "return a" })
  t.eq(#changed_words(a), 0)
end)

t.test("a tab before the changed word keeps both sides aligned", function ()
  local a = h.open("a.lua", { "local\tx = 1" })
  h.run("generate", "rename", "@@ replace lines 1-1 # rename\nlocal\ty = 1\n")
  local changed = changed_words(a)
  t.eq(#changed, 1)
  local word = h.must(changed[1], "no changed word")
  t.eq({ word[3], word[4].end_col }, { 6, 7 })
  t.eq(h.first_virt_line(a), {
    { "local   ", "AgentGenerateRemoved" },
    { "x", "AgentGenerateRemovedChanged" },
    { " = 1", "AgentGenerateRemoved" }
  })
end)

t.test("the key hint shows only with the cursor in a hunk", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "two", "@@ replace lines 2-2 # one\nlocal y = 1\n@@ replace lines 4-4 # gone\n")
  h.cursor(1)
  t.ok(not hinted(a), "hint shown outside a hunk")
  h.cursor(2)
  t.eq(h.labels(a), { " one  " .. HINT })
  h.cursor(3)
  t.ok(not hinted(a), "hint left behind")
  h.cursor(4)
  t.ok(vim.tbl_contains(h.virt_lines(a), "local d = 4 gone  " .. HINT), "deletion hint missing")
  h.cursor(2)
  t.ok(not vim.tbl_contains(h.virt_lines(a), "local d = 4 gone  " .. HINT), "deletion hint left behind")
  t.eq(h.labels(a), { " one  " .. HINT })
end)

t.test("follow-up on a hovered lines hunk targets it", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "first", "@@ replace lines 2-3 # first\nlocal y = 1\nlocal z = 3\n")
  h.cursor(1)
  h.run("generate", "elsewhere", "@@ replace lines 5-5 # last\nreturn 0\n")
  h.cursor(3)
  h.run("follow_up", "use w", "@@ selection # use w\nlocal w = 1\n")
  t.ok(h.sent[#h.sent]:find("<selection>\n2\tlocal y = 1\n3\tlocal z = 3\n</selection>", 1, true), "selection isn't the hunk")
  t.eq(h.lines(a), { "local a = 1", "local w = 1", "local d = 4", "return 0" })
  t.eq(notes_of(a), { "first · use w", "last" })
  h.cursor(2)
  hunks.decline(a)
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return 0" })
end)

t.test("follow-up on a hovered deletion inserts at its point", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "drop", "@@ replace lines 3-4 # drop c and d\n")
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "return a" })
  h.cursor(3)
  h.run("follow_up", "keep one", "@@ cursor # keep c\nlocal c = 30\n")
  local sent = h.sent[#h.sent]
  t.ok(sent:find("2\tlocal x = 1\n<cursor/>\n3\treturn a", 1, true), "cursor tag isn't at the deletion")
  t.ok(sent:find("\nCursor: on a line of its own before line 3\n", 1, true), "cursor line missing")
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local c = 30", "return a" })
  t.eq(#hunks.pending(a), 1)
  hunks.decline_all()
  t.eq(h.lines(a), A)
end)

t.test("follow-up on a deletion at the end of the buffer appends", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "drop", "@@ replace lines 5-5 # no return\n")
  t.eq(h.lines(a), vim.list_slice(A, 1, 4))
  h.cursor(4)
  h.run("follow_up", "return d", "@@ cursor # return d\nreturn d\n")
  local sent = h.sent[#h.sent]
  t.ok(sent:find("4\tlocal d = 4\n<cursor/>\n</file>", 1, true), "cursor tag isn't after the last line")
  t.ok(sent:find("\nCursor: on a line of its own after line 4, the last line\n", 1, true), "cursor line missing")
  t.eq(h.lines(a), { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return d" })
  hunks.decline_all()
  t.eq(h.lines(a), A)
end)

t.test("follow-up with no hunk and no history says so", function ()
  h.open("a.lua", A)
  generate.follow_up()
  t.eq(h.notified[#h.notified].msg, "no earlier generation in this buffer")
end)

t.test("statusline counts pending hunks across buffers", function ()
  t.eq(generate.statusline(), "")
  h.file("b.lua", B)
  local a = h.open("a.lua", A)
  h.run("generate", "rename", TWO_FILES)
  t.eq(generate.statusline(), "±2")
  h.cursor(2)
  hunks.accept(a)
  t.eq(generate.statusline(), "±1")
  t.eq(h.lines(a)[2], "local y = 1")
  vim.cmd("silent bwipeout! " .. vim.fn.bufnr("b.lua"))
  t.eq(generate.statusline(), "")
end)

t.test("picker items carry notes", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "rename", "@@ replace lines 2-2 # rename x\nlocal y = 1\n")
  local opts = h.open_picker()
  local items = opts.finder()
  t.eq(#items, 1)
  local item = h.must(items[1], "no picker item")
  t.ok(item.text:find("rename x", 1, true), "note missing from item text")
  local shown = vim.tbl_map(function (c) return c[1] end, opts.format(item))
  t.eq(shown[#shown], " rename x")
  t.eq(item.buf, a)
end)

t.test("the cursor is tagged in the file and stated after it", function ()
  h.open("a.lua", A)
  h.cursor(2, 6)
  h.run("generate", "two", "@@ cursor # two\ny")
  local sent = h.sent[#h.sent]
  t.ok(sent:find("\n2\tlocal <cursor/>x = 1\n", 1, true), "cursor tag missing")
  t.ok(sent:find('\nCursor: line 2, column 7 (before "x = 1")\n', 1, true), "cursor line missing")
end)

local BODY = { "function total(items)", "  return sum", "end" }

for col, name in pairs({ [0] = "column 0", [1] = "the indent", [2] = "the first character" }) do
  t.test("code asked for on " .. name .. " of a line goes on its own line above", function ()
    local a = h.open("a.lua", BODY)
    h.cursor(2, col)
    h.run("generate", "x", "@@ cursor # x\n  local sum = 0\n")
    t.ok(h.sent[#h.sent]:find("\n<cursor/>\n2\t  return sum\n", 1, true), "the cursor isn't shown on its own line")
    t.ok(h.sent[#h.sent]:find("\nCursor: on a line of its own before line 2\n", 1, true), "cursor line missing")
    t.eq(h.lines(a), { BODY[1], "  local sum = 0", BODY[2], BODY[3] })
    hunks.decline_all()
    t.eq(h.lines(a), BODY)
  end)
end

for order, reply in pairs({
  ["after"] = "@@ replace lines 2-2 # a\n  return a\n@@ cursor # b\n  local b = 2\n",
  ["before"] = "@@ cursor # b\n  local b = 2\n@@ replace lines 2-2 # a\n  return a\n"
}) do
  t.test("code above the cursor's line stays above it when written " .. order .. " that line is replaced", function ()
    local a = h.open("a.lua", BODY)
    h.cursor(2, 2)
    h.run("generate", "x", reply .. "@@ after line 2 # c\n  -- c\n")
    t.eq(h.lines(a), { BODY[1], "  local b = 2", "  return a", "  -- c", BODY[3] })
    hunks.decline_all()
    t.eq(h.lines(a), BODY)
  end)
end

t.test("code above the cursor's line stays above a block that replaces it and lines below", function ()
  local a = h.open("a.lua", BODY)
  h.cursor(2, 2)
  h.run("generate", "x", "@@ replace lines 2-3 # a\n  return a\nend\n@@ cursor # b\n  local b = 2\n")
  t.eq(h.lines(a), { BODY[1], "  local b = 2", "  return a", "end" })
  hunks.decline_all()
  t.eq(h.lines(a), BODY)
end)

for order, reply in pairs({
  ["before"] = "@@ cursor # b\n  local b = 2\n@@ after line 2 # c\n  return b\n",
  ["after"] = "@@ after line 2 # c\n  return b\n@@ cursor # b\n  local b = 2\n"
}) do
  t.test("code above a line the reply deletes goes above what follows that line when written " .. order .. " it", function ()
    local a = h.open("a.lua", BODY)
    h.cursor(2, 2)
    h.run("generate", "x", "@@ replace lines 2-2 # a\n" .. reply)
    t.eq(h.lines(a), { BODY[1], "  local b = 2", "  return b", BODY[3] })
  end)
end

t.test("code above the cursor's line goes below a block that replaces the lines around it", function ()
  local a = h.open("a.lua", BODY)
  h.cursor(2, 2)
  h.run("generate", "x", "@@ replace lines 1-2 # a\nfunction t()\n  return a\n@@ cursor # b\n  -- b\n")
  t.eq(h.lines(a), { "function t()", "  return a", "  -- b", BODY[3] })
end)

t.test("code asked for inside a line of code goes where the cursor is", function ()
  local a = h.open("a.lua", BODY)
  h.cursor(2, 9)
  h.run("generate", "x", "@@ cursor # x\nitems.")
  t.eq(h.lines(a), { BODY[1], "  return items.sum", BODY[3] })
end)

t.test("code above the cursor's line goes below what the reply puts after the line before", function ()
  local a = h.open("a.lua", BODY)
  h.cursor(2, 2)
  h.run("generate", "x", "@@ after line 1 # a\n  local a = 1\n@@ cursor # b\n  local b = 2\n")
  t.eq(h.lines(a), { BODY[1], "  local a = 1", "  local b = 2", BODY[2], BODY[3] })
end)

t.test("code above the cursor's line stays next to it when lines are added above meanwhile", function ()
  local a = h.open("a.lua", BODY)
  h.cursor(2, 2)
  h.queue("@@ cursor # b\n  local b = 2\n")
  h.start("generate")
  h.answer("x")
  vim.api.nvim_buf_set_lines(a, 1, 1, false, { "  mine()" })
  h.await()
  t.eq(h.lines(a), { BODY[1], "  mine()", "  local b = 2", BODY[2], BODY[3] })
end)

t.test("a file too long to send whole says which lines are shown", function ()
  local long = {}
  for i = 1, 4000 do long[i] = "line " .. i end
  h.open("long.lua", long)
  h.cursor(3000)
  h.run("generate", "x", "@@ cursor # x\ny")
  local part = "\n4000\tline 4000\n</file>\nOnly lines 1500-4000 of the file's 4000 are shown, and blocks for this file can only go in those lines.\nCursor: "
  t.ok(h.sent[#h.sent]:find(part, 1, true), "the part isn't stated")
  h.open("a.lua", A)
  h.run("generate", "x", "@@ cursor # x\ny")
  t.ok(h.sent[#h.sent]:find("\n</file>\nCursor: ", 1, true), "a whole file is said to be a part")
end)

local UNSAVED = "\nYour earlier blocks in b.lua, n.lua aren't saved, so Read and Grep show those files without them. What they define exists.\n"

t.test("a follow-up says which other files hold blocks that aren't saved", function ()
  h.file("b.lua", B)
  h.open("a.lua", A)
  local reply = "@@ replace lines 2-2 # one\nlocal y = 1\n@@ after line 1 of b.lua # two\nb\n@@ end of b.lua # three\nb\n@@ new file n.lua # four\nN1\n"
  h.run("generate", "x", reply)
  h.run("follow_up", "y", "@@ cursor # x\ny")
  t.ok(h.sent[#h.sent]:find(UNSAVED, 1, true), h.sent[#h.sent])
  h.run("generate", "y", "@@ cursor # x\ny")
  t.ok(not h.sent[#h.sent]:find("aren't saved", 1, true), "said without a follow-up")
  vim.api.nvim_buf_call(vim.fn.bufnr("n.lua"), function () vim.cmd("silent write") end)
  hunks.accept_all()
  h.run("follow_up", "z", "@@ cursor # x\ny")
  vim.fn.delete("n.lua")
  t.ok(not h.sent[#h.sent]:find("aren't saved", 1, true), "saved blocks are said not to be")
end)

for what, ask in pairs({
  ["an ask"] = function () generate.generate() end,
  ["a visual ask"] = function ()
    h.select(2, 3)
    generate.generate()
  end,
  ["a follow-up"] = function () generate.follow_up() end
}) do
  t.test(what .. " in a file that changed on disk reloads it and stops", function ()
    local a = h.open("a.lua", A)
    h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\n")
    hunks.accept_all()
    local started = #h.argv
    h.file("a.lua", { "new", unpack(A) })
    ask()
    t.eq({ h.lines(a), #h.argv, h.notified }, {
      { "new", unpack(A) }, started, { { level = "warn", msg = "a.lua changed on disk and was reloaded. Ask again" } }
    })
    t.eq(require("agent.generate.box").current(), nil)
    ask()
    t.ok(require("agent.generate.box").current(), "asking again opened no box")
  end)
end

t.test("an ask in a file written again with the same text opens", function ()
  local a = h.open("a.lua", A)
  local later = os.time() + 10
  vim.uv.fs_utime("a.lua", later, later)
  h.start("generate")
  t.ok(require("agent.generate.box").current(), "no box opened")
  t.eq({ h.lines(a), h.notified }, { A, {} })
end)

t.test("changes that aren't accepted yet outlive the file changing on disk", function ()
  local b = h.open("b.lua", B)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nreturn 3\n")
  vim.cmd("silent write")
  h.file("b.lua", { "new", unpack(B) })
  h.start("generate")
  t.ok(require("agent.generate.box").current(), "no box opened")
  t.eq({ h.lines(b), h.notified }, { { B[1], "return 3" }, {} })
  t.eq(#hunks.pending(b), 1)
end)

t.test("an ask in a buffer with unsaved changes opens though its file changed", function ()
  local a = h.open("a.lua", A)
  vim.api.nvim_buf_set_lines(a, 0, 1, false, { "mine" })
  h.file("a.lua", { "new", unpack(A) })
  h.start("generate")
  t.ok(require("agent.generate.box").current(), "no box opened")
  t.eq({ h.lines(a)[1], h.notified }, { "mine", {} })
end)

t.test("the stated cursor column counts characters, not bytes", function ()
  h.open("m.lua", { 'local s = "héllo" .. x' })
  h.cursor(1, 22)
  h.run("generate", "two", "@@ cursor # two\ny")
  local sent = h.sent[#h.sent]
  t.ok(sent:find('\nCursor: line 1, column 22 (before "x")\n', 1, true), "cursor column should count characters")
end)

t.test("the system prompt asks for notes and bounds replace-lines blocks", function ()
  h.open("a.lua", A)
  h.run("generate", "x", "@@ cursor # x\ny")
  local system = h.system_prompt()
  t.ok(system:find("a note, which is required", 1, true), "notes aren't required")
  t.ok(system:find("The note is never part of the code", 1, true), "notes may leak into code")
  t.ok(system:find("Lines above N and below M stay, so never repeat them", 1, true), "replace-lines rule missing")
end)

t.test("an unreadable header is a failed step and its text is dropped", function ()
  local steps = {} ---@type agent.gen.Step[]
  local view = require("agent.generate.view")
  local new = view.new
  h.replace(view, "new", function (o)
    local v = new(o)
    steps = v.steps
    return v
  end)
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines two # nope\nlocal q = 1\n@@ replace lines 2-2#rename\nlocal y = 1\n")
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" })
  t.eq(steps[1], { kind = "failed", label = "unreadable header: @@ replace lines two # nope" })
  t.eq(notes_of(a), { "rename" })
end)

t.test("a block mid-stream is still being written", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\nlocal z = 2\n@@ replace lines 4-4 # two\nlocal e = 4\n", 8)
  h.cursor(2)
  t.ok(not hinted(a), "hint on a hunk being written")
  t.eq(generate.statusline(), "")
  hunks.decline(a)
  t.eq(h.notified[#h.notified].msg, "claude is still writing this hunk")
  h.resume()
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local z = 2", "local c = 3", "local e = 4", "return a" })
  h.cursor(2)
  t.eq(h.labels(a)[1], " one  " .. HINT)
end)

t.test("the key hint leaves with the window and buffer and comes back", function ()
  local a = h.open("a.lua", A)
  h.file("b.lua", B)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\n")
  h.cursor(2)
  t.ok(hinted(a), "no hint in the hunk")
  vim.cmd("new")
  t.ok(not hinted(a), "hint left in another window")
  vim.cmd("wincmd p")
  h.flush()
  t.ok(hinted(a), "hint not back on entering the window")
  vim.cmd.edit("b.lua")
  t.ok(not hinted(a), "hint left in a hidden buffer")
  vim.cmd.buffer(a)
  h.flush()
  t.ok(hinted(a), "hint not back on entering the buffer")
end)

t.test("statuslines are redrawn only when the count changes", function ()
  local redraws = 0
  h.replace(vim.cmd, "redrawstatus", function (opts)
    t.eq(opts, { bang = true })
    redraws = redraws + 1
  end)
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\n@@ replace lines 4-4 # two\nlocal e = 4\n")
  t.eq({ generate.statusline(), redraws }, { "±2", 1 })
  h.cursor(2)
  h.run("follow_up", "y2", "@@ selection # again\nlocal y = 2\n")
  t.eq({ generate.statusline(), redraws }, { "±2", 1 })
  h.cursor(2)
  hunks.accept(a)
  t.eq(generate.statusline(), "±1", "counted before the redraw")
  vim.wait(100, function () return redraws == 2 end, 5)
  t.eq(redraws, 2)
end)

---@return string[]
local function buffer_basenames()
  return vim.tbl_map(function (b) return vim.fs.basename(vim.api.nvim_buf_get_name(b)) end, vim.api.nvim_list_bufs())
end

---@return string[]
local function logged_steps()
  generate.show_log()
  local lines = h.lines(vim.api.nvim_get_current_buf())
  local first = h.index_of(lines, "## Steps") + 2
  local last = h.index_of(lines, "## Reply") - 2
  return vim.list_slice(lines, first, last)
end

local PLACEHOLDERS = table.concat({
  "@@ end of PATH # a",
  "local p = 1",
  "@@ new file path # b",
  "local p = 2",
  "@@ after line 3 of <file> # c",
  "local p = 3",
  "@@ replace lines 1-2 of path/to/x.lua # d",
  "local p = 4",
  "@@ replace lines 2-2 # rename",
  "local y = 1",
  ""
}, "\n")

local REFUSED = {
  "✗ end of PATH: PATH is a placeholder, not a file path",
  "✗ new file path: path is a placeholder, not a file path",
  "✗ <file> after line 3: <file> is a placeholder, not a file path",
  "✗ x.lua lines 1-2: path/to/x.lua is a placeholder, not a file path"
}

t.test("placeholder paths are refused for every kind of header", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", PLACEHOLDERS)
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" })
  t.eq(#hunks.all(), 1)
  for _, name in ipairs(buffer_basenames()) do
    t.ok(not vim.tbl_contains({ "PATH", "path", "<file>", "x.lua" }, name), "a buffer was made for " .. name)
  end
end)

t.test("refused blocks are listed in one notification, and the log keeps every step", function ()
  h.open("a.lua", A)
  h.run("generate", "x", PLACEHOLDERS)
  t.eq(#h.notified, 1)
  t.eq(h.notified[1], { level = "warn", msg = table.concat(REFUSED, "\n") })
  local steps = vim.tbl_map(function (s) return "- " .. s end, REFUSED)
  table.insert(steps, "- ✓ lines 2-2")
  t.eq(logged_steps(), steps)
end)

t.test("a second new file for a path this reply created is refused", function ()
  h.open("a.lua", A)
  h.run("generate", "x", "@@ new file c.lua # one\nlocal c = 1\n@@ new file c.lua # again\nlocal c = 1\n")
  local c = vim.fn.bufnr("c.lua")
  t.eq(h.lines(c), { "local c = 1" })
  t.eq(#hunks.pending(c), 1)
  t.eq(h.message(1), "✗ new file c.lua: c.lua was already written by this reply")
end)

t.test("a new file after an append that created it is refused", function ()
  h.open("a.lua", A)
  h.run("generate", "x", "@@ end of c.lua # one\nlocal c = 1\n@@ new file c.lua # again\nlocal c = 2\n")
  t.eq(#hunks.pending(vim.fn.bufnr("c.lua")), 1)
  t.eq(h.message(1), "✗ new file c.lua: c.lua was already written by this reply")
end)

t.test("a new file for an empty one on disk is written, and once only", function ()
  h.file("empty.lua", {})
  h.open("a.lua", A)
  h.run("generate", "x", "@@ new file empty.lua # one\nn1\n@@ new file empty.lua # again\nn2\n")
  t.eq(h.lines(vim.fn.bufnr("empty.lua")), { "n1" })
  t.eq(h.message(1), "✗ new file empty.lua: empty.lua was already written by this reply")
end)

t.test("a new file for an empty one this reply appended to says so", function ()
  h.file("empty.lua", {})
  h.open("a.lua", A)
  h.run("generate", "x", "@@ end of empty.lua # one\nn1\n@@ new file empty.lua # again\nn2\n")
  t.eq(h.lines(vim.fn.bufnr("empty.lua")), { "n1" })
  t.eq(h.message(1), "✗ new file empty.lua: empty.lua was already written by this reply")
end)

local EMPTY = {
  ["an empty file"] = { size = 0, set = function () h.file("e.lua", {}) end },
  ["a missing file"] = { set = function () vim.fn.delete("e.lua") end },
  ["a file whose lines were all deleted unsaved"] = {
    size = 4,
    set = function () vim.api.nvim_buf_set_lines(h.open("e.lua", { "a", "b" }), 0, -1, false, {}) end
  }
}
for name, empty in pairs(EMPTY) do
  for _, at in ipairs({ "end of", "after line 0 of" }) do
    t.test(("blocks at the %s %s leave no blank line, and nothing once undone or declined"):format(at, name), function ()
      empty.set()
      h.open("a.lua", A)
      h.run("generate", "x", ("@@ %s e.lua # one\ne1\n@@ end of e.lua # two\ne2\n"):format(at))
      local e = vim.fn.bufnr("e.lua")
      t.eq({ h.lines(e), #hunks.pending(e) }, { { "e1", "e2" }, 2 })
      vim.api.nvim_set_current_buf(e)
      vim.cmd("silent undo")
      t.eq({ h.lines(e), #hunks.pending(e) }, { { "" }, 0 })
      vim.cmd("silent redo")
      t.eq({ h.lines(e), #hunks.pending(e) }, { { "e1", "e2" }, 2 })
      hunks.decline_all()
      local stat = vim.uv.fs_stat("e.lua")
      t.eq({ h.lines(e), stat and stat.size }, { { "" }, empty.size })
      h.open("a.lua", A)
      h.run("generate", "x", "@@ end of e.lua # three\ne3\n")
      t.eq(h.lines(e), { "e3" })
      vim.fn.delete("e.lua")
    end)
  end
end

t.test("a block at the end of a file holding one blank line keeps that line", function ()
  h.file("e.lua", { "" })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ end of e.lua # one\ne1\n")
  t.eq(h.lines(vim.fn.bufnr("e.lua")), { "", "e1" })
  hunks.decline_all()
  t.eq(h.must(vim.uv.fs_stat("e.lua"), "the file is gone").size, 1)
end)

t.test("a new file for one that exists is refused, on disk or open with text", function ()
  h.file("b.lua", B)
  local n = h.open("n.lua", {})
  vim.fn.delete("n.lua")
  vim.api.nvim_buf_set_lines(n, 0, -1, false, { "mine" })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ new file b.lua # more\nlocal z = 1\n@@ new file n.lua # more\nlocal z = 1\n")
  t.eq({ h.lines(vim.fn.bufnr("b.lua")), h.lines(n), #hunks.all() }, { B, { "mine" }, 0 })
  t.eq(h.message(1), "✗ new file b.lua: b.lua already exists, so nothing was added to it\n"
    .. "✗ new file n.lua: n.lua is already open with text in it, so nothing was added to it")
end)

t.test("a new file that appeared on disk after its empty buffer was opened is refused", function ()
  vim.fn.delete("late.lua")
  vim.cmd.edit("late.lua")
  h.file("late.lua", { "theirs" })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ new file late.lua # one\nlocal z = 1\n")
  t.eq({ #hunks.all(), vim.fn.readfile("late.lua") }, { 0, { "theirs" } })
  t.eq(h.message(1), "✗ new file late.lua: late.lua already exists, so nothing was added to it")
end)

t.test("a new file still pending from an earlier run is refused until that is resolved", function ()
  h.open("a.lua", A)
  h.run("generate", "x", "@@ new file n.lua # one\nn1\n")
  h.run("generate", "x", "@@ new file n.lua # two\nN1\n")
  t.eq(h.lines(vim.fn.bufnr("n.lua")), { "n1" })
  t.eq(h.message(1), "✗ new file n.lua: n.lua is still pending from an earlier reply. Accept or decline it first")
  hunks.decline_all()
  h.run("generate", "x", "@@ new file n.lua # three\nN1\n")
  t.eq({ h.lines(vim.fn.bufnr("n.lua")), #hunks.all() }, { { "N1" }, 1 })
end)

t.test("a clean run shows no notification while running or after", function ()
  local panel = 0
  h.replace(Snacks.notifier, "notify", function () panel = panel + 1 end)
  local a = h.open("a.lua", A)
  h.run("generate", "x", {
    text = "@@ replace lines 2-2 # one\nlocal y = 1\n@@ replace lines 4-4 # two\nlocal e = 4\n",
    pause = 10,
    tools = { { name = "Grep", input = { pattern = "x" } } }
  })
  vim.wait(350)
  h.resume()
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3", "local e = 4", "return a" })
  t.eq({ panel, h.notified }, { 0, {} })
end)

t.test("a failed run lists its error with the refused blocks", function ()
  h.open("a.lua", A)
  h.queue({ text = "@@ end of PATH # a\nlocal p = 1\n@@ replace lines 2-2 # one\nlocal y = 1\n", pause = 12 })
  h.start("generate")
  h.answer("x")
  h.await()
  h.exit(1, "boom")
  t.eq(h.notified, { {
    level = "error",
    msg = "✗ end of PATH: PATH is a placeholder, not a file path\n✗ claude exited 1: boom"
  } })
end)

t.test("a stopped run with nothing refused says nothing", function ()
  local a = h.open("a.lua", A)
  h.queue({ text = "@@ replace lines 2-2 # one\nlocal y = 1\n@@ replace lines 4-4 # two\nlocal e = 4\n", pause = 8 })
  h.start("generate")
  h.answer("x")
  h.await()
  vim.api.nvim_set_current_buf(a)
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "x", false)
  h.flush()
  t.eq(generate.statusline(), "±1", "the run didn't stop")
  t.eq(h.notified, {})
end)

t.test("a block after a tool call lands", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", {
    text = "@@ after line 1 # one\nlocal b = 2",
    after = { { name = "Read", input = { file_path = "b.lua" } }, "@@ after line 4 # two\nlocal e = 5\n" }
  })
  t.eq(h.lines(a), { "local a = 1", "local b = 2", "local x = 1", "local c = 3", "local d = 4", "local e = 5", "return a" })
  t.eq(#hunks.pending(a), 2)
  t.eq(h.notified, {})
  t.eq(logged_steps(), { "- ✓ after line 1", "- ✓ read b.lua", "- ✓ after line 4" })
end)

t.test("code after a tool call with no header is a failed step", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", {
    text = "@@ replace lines 2-2 # one\nlocal y = 1\n",
    after = { { name = "Glob", input = { pattern = vim.NIL } }, "local z = 2\n" }
  })
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" })
  t.eq(h.notified, { { level = "warn", msg = "✗ no header after a tool call: local z = 2" } })
end)

t.test("an error result says what went wrong and keeps what was written", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", {
    text = "@@ replace lines 2-2 # one\nlocal y = 1\n",
    result = { type = "result", subtype = "error_during_execution", is_error = true, errors = { "boom" } }
  })
  t.eq(h.lines(a)[2], "local y = 1")
  t.eq(#hunks.pending(a), 1)
  t.eq(h.notified, { { level = "error", msg = "✗ boom" } })
end)

t.test("a reply cut at the token limit doesn't act on its last header", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", {
    text = "@@ replace lines 2-2 # one\nlocal y = 1\n@@ replace lines 4-4",
    result = { type = "result", subtype = "success", is_error = false, result = "", stop_reason = "max_tokens" }
  })
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" })
  t.eq(h.notified, { { level = "error", msg = "✗ the reply was cut off at the output token limit" } })
end)

local CUT_OFF = { level = "error", msg = "✗ the reply was cut off before its end" }

t.test("a cut reply that succeeds without streaming the rest is a failed run", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", { text = "@@ replace lines 2-4 # table\nlocal x = {\n  1,\n", after = { {} } })
  t.eq(h.lines(a), { "local a = 1", "local x = {", "  1,", "return a" })
  t.eq(h.notified, { CUT_OFF })
  t.eq(#hunks.pending(a), 1)
  hunks.decline_all()
  t.eq(h.lines(a), A)
end)

t.test("a cut reply with no header writes nothing", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", { text = "local function f()\n  return ", after = { {} } })
  t.eq(h.lines(a), A)
  t.eq(h.notified, { CUT_OFF })
end)

t.test("claude exiting 0 with no result finishes a whole reply", function ()
  local a = h.open("a.lua", { "" })
  h.run("generate", "x", { text = "local b = 2", result = false })
  t.eq(h.lines(a), { "local b = 2" })
  t.eq(h.notified, {})
  t.eq(#hunks.pending(a), 1)
end)

t.test("claude exiting 0 with no result mid-message is a failed run", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", { text = "@@ replace lines 2-2 # one\nlocal y = 1\n", after = { {} }, result = false })
  t.eq(h.lines(a)[2], "local y = 1")
  t.eq(h.notified, { CUT_OFF })
  t.eq(#hunks.pending(a), 1)
end)

t.test("an aside between tool calls after a block is dropped", function ()
  local a = h.open("a.lua", A)
  local read = { name = "Read", input = { file_path = "b.lua" } }
  h.run("generate", "x", {
    text = "@@ after line 1 # one\nlocal b = 2\n",
    after = { read, "Now let me check the callers.\n", read, "@@ after line 4 # two\nlocal e = 5\n" }
  })
  t.eq(h.lines(a), { "local a = 1", "local b = 2", "local x = 1", "local c = 3", "local d = 4", "local e = 5", "return a" })
  t.eq(h.notified, {})
end)

t.test("a message cut at the token limit ends the run before another can write", function ()
  local a = h.open("a.lua", A)
  local cut = "@@ replace lines 2-2 # one\nlocal y = 1\n@@ after line 4 # two\nlocal e = "
  h.queue({
    text = cut,
    pause = math.ceil(#cut / 5) + 2,
    after = { { stop_reason = "max_tokens" }, "Going on:\n\n```lua\n5\n```\n" .. cut .. "5\n" }
  })
  h.start("generate")
  h.answer("x")
  h.await()
  local written = { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "local e = ", "return a" }
  t.eq(h.lines(a), written)
  t.ok(h.killed(), "claude is still running")
  h.resume()
  t.eq(h.lines(a), written)
  t.eq(h.notified, { { level = "error", msg = "✗ the reply was cut off at the output token limit" } })
  t.eq(#hunks.pending(a), 2)
  t.eq(vim.tbl_map(function (i) return i.text end, vim.fn.getqflist()), {
    "claude: lines 2-2 · one · pending", "claude: after line 4 · two · pending"
  })
  hunks.decline_all()
  t.eq(h.lines(a), A)
end)

t.test("a message started again after a dropped connection ends the run", function ()
  local first = "@@ replace lines 2-2 # one\nlocal y = 1\n@@ after line 4 # two\nlocal e = "
  for _, dropped in ipairs({ {}, { unfinished = "Read" } }) do
    h.notified = {}
    local a = h.open("a.lua", A)
    h.queue({
      text = first,
      pause = math.ceil(#first / 5) + (dropped.unfinished and 4 or 3),
      after = { dropped, first .. "5\n" }
    })
    h.start("generate")
    h.answer("x")
    h.await()
    local written = { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "local e = ", "return a" }
    t.eq(h.lines(a), written)
    t.ok(h.killed(), "claude is still running")
    h.resume()
    t.eq(h.lines(a), written)
    t.eq(h.notified, { { level = "error", msg = "✗ claude broke off its reply and started again" } })
    t.eq(#hunks.pending(a), 2)
    hunks.decline_all()
    t.eq(h.lines(a), A)
  end
end)

t.test("a message after a whole one that ended in a block goes on with the reply", function ()
  h.open("a.lua", A)
  h.run("generate", "x", {
    text = "@@ replace lines 2-2 # one\nlocal y = 1\n",
    after = { { stop_reason = "tool_use" }, "Now the return.\n@@ replace lines 5-5 # two\nreturn y\n" }
  })
  t.eq(h.notified, {})
  t.eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return y" })
end)

t.test("a message started again after prose alone writes its blocks once", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", {
    text = "Let me look",
    after = { { unfinished = "Read" }, "Let me look\n@@ replace lines 2-2 # one\nlocal y = 1\n" }
  })
  t.eq(h.lines(a), { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" })
  t.eq(h.notified, {})
  t.eq(logged_steps(), { "- ✓ lines 2-2" })
end)

---@param lines string[] what the user put above b.lua's lines without saving
---@return integer a, integer b
local function with_unsaved_b(lines)
  h.file("b.lua", B)
  local b = h.open("b.lua", B)
  vim.api.nvim_buf_set_lines(b, 0, 0, false, lines)
  return h.open("a.lua", A), b
end

t.test("blocks land on the lines claude read on disk in a file with unsaved changes above them", function ()
  local _, b = with_unsaved_b({ "-- unsaved", "return 2" })
  h.run("generate", "x", table.concat({
    "@@ replace lines 2-2 of b.lua # one",
    "return 3",
    "@@ after line 1 of b.lua # two",
    "print('more')",
    "@@ after line 0 of b.lua # three",
    "-- top",
    "@@ end of b.lua # four",
    "-- end",
    ""
  }, "\n"))
  t.eq(h.lines(b), { "-- top", "-- unsaved", "return 2", "print('hi')", "print('more')", "return 3", "-- end" })
  t.eq(h.notified, {})
  hunks.decline_all()
  t.eq(h.lines(b), { "-- unsaved", "return 2", "print('hi')", "return 2" })
end)

t.test("blocks are refused on lines of another file with unsaved changes on or between them", function ()
  h.file("b.lua", { "b1", "b2", "b3", "b4", "b5", "b6", "b7" })
  local b = h.open("b.lua", { "b1", "b2", "b3", "b4", "b5", "b6", "b7" })
  vim.api.nvim_buf_set_lines(b, 5, 6, false, {})
  vim.api.nvim_buf_set_lines(b, 3, 3, false, { "mine" })
  vim.api.nvim_buf_set_lines(b, 1, 2, false, { "changed" })
  local unsaved = { "b1", "changed", "b3", "mine", "b4", "b5", "b7" }
  t.eq(h.lines(b), unsaved)
  h.open("a.lua", A)
  h.run("generate", "x", table.concat({
    "@@ replace lines 2-2 of b.lua # changed",
    "@@ after line 2 of b.lua # changed",
    "x",
    "@@ replace lines 1-3 of b.lua # changed inside",
    "@@ replace lines 3-4 of b.lua # one between",
    "@@ replace lines 5-6 of b.lua # last one deleted",
    "@@ replace lines 5-7 of b.lua # one inside deleted",
    "@@ replace lines 8-8 of b.lua # not there",
    "@@ replace lines 4-5 of b.lua # fine",
    "B45",
    "@@ after line 3 of b.lua # fine",
    "after 3",
    ""
  }, "\n"))
  t.eq(h.lines(b), { "b1", "changed", "b3", "after 3", "mine", "B45", "b7" })
  local why = ": b.lua has unsaved changes there, so those lines aren't the ones claude read. Save it and ask again"
  t.eq(vim.split(h.message(1), "\n"), {
    "✗ b.lua lines 2-2" .. why, "✗ b.lua after line 2" .. why, "✗ b.lua lines 1-3" .. why, "✗ b.lua lines 3-4" .. why,
    "✗ b.lua lines 5-6" .. why, "✗ b.lua lines 5-7" .. why, "✗ b.lua lines 8-8" .. why
  })
  hunks.decline_all()
  t.eq(h.lines(b), unsaved)
end)

t.test("a run after one whose hunks in another file are pending lands on that file's lines as saved", function ()
  h.file("b.lua", B)
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 1-1 of b.lua # one\nprint('a')\nprint('b')\n")
  h.run("generate", "x", "@@ replace lines 2-2 of b.lua # two\nreturn 3\n")
  local b = vim.fn.bufnr("b.lua")
  t.eq({ h.lines(b), h.notified }, { { "print('a')", "print('b')", "return 3" }, {} })
  hunks.decline_all()
  t.eq(h.lines(b), B)
end)

t.test("line numbers in a file that isn't on disk yet are refused in a later run", function ()
  h.open("a.lua", A)
  h.run("generate", "x", "@@ new file n.lua # one\nn1\nn2\n")
  h.run("generate", "x", "@@ replace lines 1-1 of n.lua # two\nN1\n")
  t.eq(h.lines(vim.fn.bufnr("n.lua")), { "n1", "n2" })
  t.eq(h.message(1), "✗ n.lua lines 1-1: n.lua has pending changes from an earlier reply, so those lines aren't the ones claude read. Accept or decline them and ask again")
end)

t.test("claude not starting says why, leaves nothing behind and doesn't block the next run", function ()
  local a = h.open("a.lua", A)
  local real = vim.system
  h.replace(vim, "system", function () error("ENOENT: claude", 0) end)
  generate.generate()
  vim.system = real
  t.eq(h.notified, { { level = "error", msg = "couldn't start claude: ENOENT: claude" } })
  t.eq({ require("agent.generate.box").current(), vim.api.nvim_buf_get_extmarks(a, -1, 0, -1, {}) }, { nil, {} })
  h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\n")
  t.eq(h.lines(a)[2], "local y = 1")
end)

t.test("a fix names the diagnostics on the line before those that cover it", function ()
  local a = h.open("a.lua", A)
  local ns = vim.api.nvim_create_namespace("generate_spec")
  vim.diagnostic.set(ns, a, {
    { lnum = 0, end_lnum = 3, col = 0, end_col = 1, message = "covers", severity = vim.diagnostic.severity.WARN },
    { lnum = 1, col = 0, message = "here", severity = vim.diagnostic.severity.HINT }
  }, {})
  h.cursor(2)
  h.run("fix", "", "")
  local sent = vim.split(h.must(h.sent[1], "nothing was sent"), "\n")
  t.eq(vim.list_slice(sent, h.index_of(sent, "- line 2 hint: here"), #sent - 1), {
    "- line 2 hint: here",
    "These diagnostics start earlier and also cover the selected lines:",
    "- line 1 warn: covers"
  })
  local on_line, covering = vim.diagnostic.get(a, { severity = 4 }), vim.diagnostic.get(a, { severity = 2 })
  t.eq(prompt.subject({ kind = "fix", row = 1, diagnostics = on_line, context = covering }), "fix: here")
  t.eq(prompt.subject({ kind = "fix", row = 1, diagnostics = {}, context = covering }), "fix: covers")
end)

local ORDERS = {
  { "replace 2|R", "after 1|T", "after 1|F", want = "l1 T F R l3" },
  { "replace 1|R", "after 0|T", "after 0|F", want = "T F R l2 l3" },
  { "replace 3|R", "after 2|T", "after 2|F", "after 3|L", want = "l1 l2 T F R L" },
  { "after 1|T", "replace 2|R", "after 1|F", "after 2|G", want = "l1 T F R G l3" },
  { "replace 2|R", "after 1|T", "replace 1|Q", want = "Q T R l3" },
  { "replace 1|", "after 0|T", "after 1|F", "after 0|G", want = "T G F l2 l3" },
  { "replace 1|", "replace 2|R", "after 1|T", want = "T R l3" },
  { "replace 1-3|", "after 0|T", "after 2|F", "after 3|G", want = "T F G" },
  { "replace 1-3|R", "after 1|T", "after 3|F", "after 1|G", want = "R T G F" },
  { "replace 3|", "after 3|T", "after 2|F", want = "l1 l2 F T" },
  { "replace 1-3|R", "after 1|T", "after 3|F", "after 1|G", "after 3|H", want = "R T G F H" },
  { "replace 1-3|", "after 2|F", "after 1|T", want = "T F" },
  { "replace 1|", "replace 2|", "after 2|F", "after 1|T", want = "T F l3" }
}
for _, order in ipairs(ORDERS) do
  t.test("blocks land in the order of their lines: " .. table.concat(order, ", "), function ()
    local lines = { "l1", "l2", "l3" }
    local reply = {}
    for _, block in ipairs(order) do
      local kind, line, text = block:match("^(%a+) ([%d-]+)|(.*)$")
      table.insert(reply, ("@@ %s %s # n\n"):format(kind == "after" and "after line" or "replace lines", line))
      if text ~= "" then table.insert(reply, text .. "\n") end
    end
    local a = h.open("a.lua", lines)
    h.run("generate", "x", table.concat(reply))
    t.eq({ table.concat(h.lines(a), " "), h.notified }, { order.want, {} })
    hunks.decline_all()
    t.eq(h.lines(a), lines)
  end)
end

t.test("a selection is still replaced after blocks written right above it", function ()
  local a = h.open("a.lua", { "l1", "l2", "l3", "l4" })
  h.select(2, 3)
  h.run("generate", "x", "@@ after line 1 # n\nT\nU\n@@ after line 1 # n\nV\n@@ selection # n\nS\n@@ after line 3 # n\nW\n")
  t.eq({ h.lines(a), h.notified }, { { "l1", "T", "U", "V", "S", "W", "l4" }, {} })
  hunks.decline_all()
  t.eq(h.lines(a), { "l1", "l2", "l3", "l4" })
end)

t.test("a block above a line that isn't selected leaves that line out of the selection", function ()
  local a = h.open("a.lua", { "l1", "l2", "l3", "l4" })
  h.select(3, 3)
  h.run("generate", "x", "@@ after line 1 # n\nT\n@@ selection # n\nS\n")
  t.eq({ h.lines(a), h.notified }, { { "l1", "T", "l2", "S", "l4" }, {} })
end)

t.test("a selection deleted while a block is written right above it is written where it was", function ()
  local a = h.open("a.lua", { "l1", "l2", "l3", "l4" })
  h.select(2, 3)
  h.queue({ text = "@@ after line 1 # n\nT\nU\n@@ selection # n\nS\n", pause = 5 })
  h.start("generate")
  h.answer("x")
  h.await()
  t.eq(h.lines(a), { "l1", "T", "U", "l2", "l3", "l4" })
  vim.api.nvim_buf_set_lines(a, 3, 5, false, {})
  h.resume()
  t.eq({ h.lines(a), h.notified }, { { "l1", "T", "U", "S", "l4" }, {} })
end)

t.test("a line past the end of another file isn't put down to the file changing", function ()
  local b = h.open("b.lua", B)
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 9-9 of b.lua # n\nT\n@@ after line 9 of b.lua # n\nU\n")
  t.eq(h.lines(b), B)
  t.eq(h.message(1), "✗ b.lua lines 9-9: lines 9-9 aren't all in b.lua\n✗ b.lua after line 9: line 9 isn't in b.lua")
end)

local FOUR = { "b1", "b2", "b3", "b4" }

t.test("a block lands on its line in a file that changed since its buffer was loaded, and is saved", function ()
  local b = h.open("b.lua", FOUR)
  h.file("b.lua", { "new", unpack(FOUR) })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 3-3 of b.lua # one\nB2\n")
  t.eq({ h.lines(b), h.notified }, { { "new", "b1", "B2", "b3", "b4" }, {} })
  hunks.accept_all()
  t.eq({ vim.fn.readfile("b.lua"), vim.bo[b].modified }, { { "new", "b1", "B2", "b3", "b4" }, false })
end)

t.test("undoing a block takes back only it when the file was reloaded for it", function ()
  local b = h.open("b.lua", FOUR)
  h.file("b.lua", { "new", unpack(FOUR) })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 3-3 of b.lua # one\nB2\n@@ after line 5 of b.lua # two\nB5\n")
  vim.api.nvim_set_current_buf(b)
  vim.cmd("silent undo | silent write")
  t.eq({ h.lines(b), vim.fn.readfile("b.lua") }, { { "new", unpack(FOUR) }, { "new", unpack(FOUR) } })
  vim.cmd("silent undo")
  t.eq(h.lines(b), FOUR)
end)

for name, opts in pairs({ ["with noautoread"] = { file = { "new", unpack(FOUR) } }, ["whose file is gone"] = {} }) do
  t.test("nvim isn't made to ask about a buffer " .. name, function ()
    local b = h.open("b.lua", FOUR)
    vim.bo[b].autoread = opts.file == nil
    local asked = false
    vim.api.nvim_create_autocmd("FileChangedShell", { buffer = b, callback = function () asked = true end })
    vim.fn.delete("b.lua")
    if opts.file then h.file("b.lua", opts.file) end
    h.open("a.lua", A)
    h.run("generate", "x", "@@ replace lines 9-9 of b.lua # one\nB9\n")
    t.eq({ h.lines(b), asked, h.message(1) }, { FOUR, false, "✗ b.lua lines 9-9: lines 9-9 aren't all in b.lua" })
  end)
end

t.test("lines a buffer that is out of date doesn't have ask for a reload", function ()
  local b = h.open("b.lua", FOUR)
  vim.bo[b].autoread = false
  h.file("b.lua", { "b1", "theirs", "b3", "b4" })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 of b.lua # one\nB2\n@@ replace lines 3-3 of b.lua # two\nB3\n")
  t.eq(h.lines(b), { "b1", "b2", "B3", "b4" })
  t.eq(h.message(1), "✗ b.lua lines 2-2: the buffer of b.lua is out of date there. Reload it with :edit and ask again")
end)

--- Runs `reply` once claude has read b.lua, with `change` made in between.
---@param reply  string
---@param change fun()
---@param path?  string what claude reads it as
local function after_reading(reply, change, path)
  h.open("a.lua", A)
  h.queue({ text = reply, pause = 4, tools = { { name = "Read", input = { file_path = vim.fn.fnamemodify(path or "b.lua", ":p") } } } })
  h.start("generate")
  h.answer("x")
  h.await()
  change()
  h.resume()
end

t.test("a block goes by the lines claude read when the file changes before it lands", function ()
  local b = h.open("b.lua", FOUR)
  after_reading("@@ replace lines 2-2 of b.lua # one\nB2\n@@ replace lines 4-4 of b.lua # two\nB4\n", function ()
    h.file("b.lua", { "new", "b1", "b2", "b3", "theirs" })
  end)
  t.eq(h.lines(b), { "new", "b1", "B2", "b3", "theirs" })
  t.eq(h.message(1), "✗ b.lua lines 4-4: b.lua changed on disk there after claude read it. Ask again")
end)

t.test("a block goes by the lines claude read when the buffer has unsaved changes and the file changes too", function ()
  local b = h.open("b.lua", FOUR)
  vim.api.nvim_buf_set_lines(b, 0, 0, false, { "mine" })
  after_reading("@@ replace lines 2-2 of b.lua # one\nB2\n", function () h.file("b.lua", { "new", unpack(FOUR) }) end)
  t.eq({ h.lines(b), h.notified }, { { "mine", "b1", "B2", "b3", "b4" }, {} })
end)

t.test("a block refused in a buffer with unsaved changes doesn't make nvim ask about its file", function ()
  local b = h.open("b.lua", FOUR)
  vim.api.nvim_buf_set_lines(b, 1, 2, false, { "mine" })
  local asked = false
  vim.api.nvim_create_autocmd("FileChangedShell", { buffer = b, callback = function () asked = true end })
  after_reading("@@ replace lines 2-2 of b.lua # one\nB2\n", function () h.file("b.lua", { "new", unpack(FOUR) }) end)
  t.eq({ h.lines(b), asked, #h.notified }, { { "b1", "mine", "b3", "b4" }, false, 1 })
end)

t.test("the line break that ends a file isn't another line", function ()
  t.eq(require("agent.generate.seen").map("b1\nb2\n", "utf-8", { "b1", "b2" }, "stale").count, 2)
end)

t.test("declining a block that replaced a file's one blank line leaves that line", function ()
  local b = h.open("b.lua", { "" })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 1-1 of b.lua # one\nB1\n")
  t.eq(h.lines(b), { "B1" })
  hunks.decline_all()
  vim.api.nvim_buf_call(b, function () vim.cmd("silent write") end)
  t.eq(vim.fn.getfsize("b.lua"), 1)
end)

t.test("a block goes by the lines claude read through a link to the file", function ()
  local b = h.open("b.lua", FOUR)
  vim.uv.fs_symlink(vim.fn.fnamemodify("b.lua", ":p"), "link.lua")
  after_reading("@@ replace lines 2-2 of b.lua # one\nB2\n", function () h.file("b.lua", { "new", unpack(FOUR) }) end, "link.lua")
  vim.fn.delete("link.lua")
  t.eq({ h.lines(b), h.notified }, { { "new", "b1", "B2", "b3", "b4" }, {} })
end)

t.test("lines keep their numbers below one that holds a NUL", function ()
  h.file("b.lua", { "b1", "x\ny", "b3", "b4" })
  vim.cmd.edit("b.lua")
  local b = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(b, 0, 0, false, { "mine" })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 of b.lua # one\nB2\n@@ replace lines 4-4 of b.lua # two\nB4\n")
  t.eq({ h.lines(b), h.notified }, { { "mine", "b1", "B2", "b3", "B4" }, {} })
  t.ok(vim.tbl_contains(h.virt_lines(b), "x^@y"), "the replaced line isn't shown")
end)

t.test("a block lands on a line ending in a CR among ones that don't, whichever of the two has it", function ()
  local b = h.open("b.lua", { "b1\r", "b2", "b3" })
  vim.api.nvim_buf_set_lines(b, 1, 2, false, { "b2\r" })
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 1-1 of b.lua # one\nB1\n@@ replace lines 2-2 of b.lua # two\nB2\n")
  t.eq({ h.lines(b), h.notified }, { { "B1", "B2", "b3" }, {} })
end)

t.test("a named pipe isn't read", function ()
  local path = vim.fn.fnamemodify("pipe", ":p")
  vim.system({ "mkfifo", path }):wait()
  local writer = vim.system({ "sh", "-c", 'echo x > "$0"', path }, { timeout = 5000 })
  local got = require("agent.generate.seen").snapshot(path)
  writer:kill("sigkill")
  writer:wait()
  vim.fn.delete(path)
  t.eq(got, nil)
end)

for name, set in pairs({
  ["with CRLF"] = "fileformat=dos",
  ["in latin1"] = "fileencoding=latin1",
  ["in UTF-16"] = "fileencoding=utf-16le bomb",
  ["with a byte order mark"] = "bomb"
}) do
  t.test("a block lands in a file " .. name, function ()
    local b = h.open("b.lua", { "é1", "é2" })
    vim.cmd("setlocal " .. set)
    vim.cmd("silent write | silent edit")
    vim.api.nvim_buf_set_lines(b, 0, 0, false, { "mine" })
    h.open("a.lua", A)
    h.run("generate", "x", "@@ after line 1 of b.lua # one\nE\n@@ replace lines 2-2 of b.lua # two\nE2\n")
    t.eq({ h.lines(b), h.notified }, { { "mine", "é1", "E", "E2" }, {} })
  end)
end

t.test("our own writes to another file don't count as unsaved changes", function ()
  h.file("b.lua", B)
  h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 1-1 of b.lua # one\nprint('yo')\n@@ after line 2 of b.lua # two\n-- end\n")
  t.eq(h.lines(vim.fn.bufnr("b.lua")), { "print('yo')", "return 2", "-- end" })
  t.eq(h.notified, {})
end)

t.test("the prompt's own buffer keeps its line numbers when it has unsaved changes", function ()
  local a = h.open("a.lua", A)
  vim.api.nvim_buf_set_lines(a, 0, 0, false, { "-- unsaved" })
  h.run("generate", "x", "@@ replace lines 3-3 of a.lua # one\nlocal y = 1\n")
  t.eq(h.lines(a), { "-- unsaved", "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" })
end)

t.test("a run that throws while finishing leaves no spinner, stop maps or marks", function ()
  local log = require("agent.generate.log")
  h.replace(log, "record", function () error("no log", 0) end)
  local a = h.open("a.lua", A)
  h.queue({ text = "@@ replace lines 2-2 # one\nlocal y = 1\nlocal z = 1\n", pause = 8 })
  h.start("generate")
  h.answer("x")
  h.await()
  local stop = vim.fn.maparg("<Esc>", "n", false, true)
  t.eq(stop.desc, "agent: stop generating")
  stop.callback()
  t.eq(h.notified, { { level = "error", msg = "couldn't finish the generation: no log" } })
  t.eq(vim.fn.maparg("<Esc>", "n"), "")
  vim.wait(150)
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if name:match("^agent_generate_%d+$") then t.eq(h.extmarks(a, ns), {}, "the run's marks are left") end
    for _, m in ipairs(h.extmarks(a, ns)) do
      local chunk = (m[4].virt_text or {})[1]
      t.ok(not (chunk and chunk[2] == "AgentGenerateStatus"), "the spinner is still up")
    end
  end
end)

---@param pid integer
---@return boolean
local function alive(pid)
  return vim.uv.kill(pid, 0) == 0
end

t.test("a signal that ends Neovim stops claude", function ()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local pid_file = dir .. "/pid"
  vim.fn.writefile({ "#!/bin/sh", 'echo $$ > "$PID_FILE.tmp" && mv "$PID_FILE.tmp" "$PID_FILE"', "exec sleep 60" }, dir .. "/claude")
  vim.uv.fs_chmod(dir .. "/claude", 493)
  vim.fn.writefile({
    ("vim.o.runtimepath = %q"):format(vim.o.runtimepath),
    ("package.path = %q"):format(package.path),
    'vim.schedule(function () require("agent.generate").generate() end)',
    'vim.fn.timer_start(500, function () if vim.uv.os_getppid() == 1 then vim.cmd("qall!") end end, { ["repeat"] = -1 })'
  }, dir .. "/init.lua")
  local child = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n", "-S", dir .. "/init.lua" }, {
    env = { PATH = dir .. ":" .. vim.env.PATH, PID_FILE = pid_file }
  })
  local started = vim.wait(60000, function () return vim.uv.fs_stat(pid_file) ~= nil end, 10)
  if not started then child:kill("sigkill") end
  t.ok(started, "claude never started")
  local pid = vim.fn.str2nr(h.must(vim.fn.readfile(pid_file)[1], "no pid"))
  child:kill("sigterm")
  child:wait(30000)
  local stopped = vim.wait(15000, function () return not alive(pid) end, 10)
  if not stopped then vim.uv.kill(pid, "sigkill") end
  t.ok(stopped, "claude outlived Neovim")
end)

t.test("a block whose window can't be shown is still closed", function ()
  local view = require("agent.generate.view")
  local new = view.new
  h.replace(view, "new", function (o)
    local v = new(o)
    v.track = function () error("no window", 0) end
    return v
  end)
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\n")
  t.eq(h.notified, { { level = "error", msg = "✗ no window" } })
  hunks.decline_all()
  t.eq(h.lines(a), A)
end)

local UGLY = {
  "local M = {}", "", "", "function M.a(x)", "    return   x+1", "end", "", "call(one, two)", "local t = {", "1,", "2 }", "", "return M"
}
local PRETTY = {
  "local M = {}", "", "function M.a(x)", "  return x + 1", "end", "", "call(", "  one,", "  two", ")", "local t = { 1, 2 }", "", "return M"
}

--- As emmylua_ls does on save: one edit over the whole document.
---@param buf   integer
---@param lines string[]
local function format(buf, lines)
  local range = { start = { line = 0, character = 0 }, ["end"] = { line = vim.api.nvim_buf_line_count(buf), character = 0 } }
  vim.lsp.util.apply_text_edits({ { range = range, newText = table.concat(lines, "\n") .. "\n" } }, buf, "utf-8")
end

--- Runs `reply` in a.lua, calling `meanwhile` once `first` of it is in.
---@param lines     string[]
---@param first     string a block with a note
---@param rest      string
---@param meanwhile fun(buf: integer)
---@param setup?    fun(buf: integer) before the run
---@return integer buf
local function interrupted(lines, first, rest, meanwhile, setup)
  vim.cmd("silent! %bwipeout!")
  local a = h.open("a.lua", lines)
  if setup then setup(a) end
  local cut = first:gsub("# n", "# n" .. ("n"):rep(-#first % 5), 1)
  h.run("generate", "x", { text = cut .. "\n" .. rest, pause = math.floor(#cut / 5) })
  vim.cmd("let &l:undolevels = &l:undolevels")
  meanwhile(a)
  h.resume()
  return a
end

local FIRST = "@@ after line 12 # n\nlast()"

---@param block string
---@return string[] lines without the first block's
---@return string? said
local function after_format(block)
  local a = interrupted(UGLY, FIRST, block, function (buf)
    local now = vim.list_extend(vim.list_slice(PRETTY, 1, 12), { "last()", "return M" })
    format(buf, now)
  end)
  local said = h.notified[1] and h.message(1)
  local out = vim.tbl_filter(function (l) return l ~= "last()" end, h.lines(a))
  hunks.decline_all()
  t.eq(h.lines(a), PRETTY, "declined after " .. block)
  h.notified = {}
  return out, said
end

---@param first integer
---@param last  integer inclusive
---@return string[] PRETTY with a line `new` instead of those
local function pretty_with(first, last)
  local out = vim.list_slice(PRETTY, 1, first - 1)
  table.insert(out, "new")
  return vim.list_extend(out, PRETTY, last + 1)
end

t.test("blocks land by the lines claude read after a formatter replaced the whole buffer", function ()
  t.eq({ after_format("@@ replace lines 5-5 # n\nnew\n") }, { pretty_with(4, 4) }, "reindented")
  t.eq({ after_format("@@ after line 6 # n\nnew\n") }, { pretty_with(6, 5) }, "same")
  t.eq({ after_format("@@ replace lines 13-13 # n\nnew\n") }, { pretty_with(13, 13) }, "last")
  t.eq({ after_format("@@ replace lines 4-6 # n\nnew\n") }, { pretty_with(3, 5) }, "range")
end)

t.test("a line a formatter split is all of its new lines", function ()
  t.eq({ after_format("@@ after line 8 # n\nnew\n") }, { pretty_with(11, 10) })
  t.eq({ after_format("@@ replace lines 8-8 # n\nnew\n") }, { pretty_with(7, 10) })
end)

t.test("lines a formatter joined are replaced together or not at all", function ()
  t.eq({ after_format("@@ after line 10 # n\nnew\n") }, { pretty_with(12, 11) })
  t.eq({ after_format("@@ replace lines 9-11 # n\nnew\n") }, { pretty_with(11, 11) })
  t.eq({ after_format("@@ replace lines 10-10 # n\nnew\n") }, { PRETTY, "✗ lines 10-10: lines 10-10 are mixed with others in a.lua now" })
end)

t.test("a blank line a formatter took out still says where it was", function ()
  t.eq({ after_format("@@ after line 3 # n\nnew\n") }, { pretty_with(3, 2) })
  t.eq({ after_format("@@ replace lines 3-3 # n\nnew\n") }, { pretty_with(3, 2) })
  t.eq({ after_format("@@ replace lines 3-4 # n\nnew\n") }, { pretty_with(3, 3) })
  local both = pretty_with(2, 2)
  table.insert(both, 3, "more")
  t.eq({ after_format("@@ after line 3 # n\nmore\n@@ replace lines 2-3 # n\nnew\n") }, { both })
end)

t.test("a filter over the whole buffer that changes nothing keeps every line", function ()
  local a = interrupted(A, "@@ replace lines 1-1 # n\nlocal z = 1", "@@ after line 2 # n\nnew\n@@ replace lines 4-5 # n\nend\n", function ()
    vim.cmd("silent %!cat")
  end)
  t.eq(h.lines(a), { "local z = 1", "local x = 1", "new", "local c = 3", "end" })
  t.eq(h.notified, {})
end)

t.test("undoing or redoing a format while claude writes keeps the lines", function ()
  local rest = "@@ replace lines 5-5 # n\nnew\n@@ after line 8 # n\nmore\n"
  ---@param steps string
  ---@return string[]
  local function run(steps)
    local a = interrupted(UGLY, FIRST, rest, function (buf)
      format(buf, vim.list_extend(vim.list_slice(PRETTY, 1, 12), { "last()", "return M" }))
      for _, step in ipairs(vim.split(steps, " ")) do vim.cmd("silent " .. step) end
    end)
    t.eq(h.notified, {}, steps)
    return h.lines(a)
  end
  local ugly = vim.deepcopy(UGLY)
  ugly[5], ugly[8], ugly[12] = "new", "call(one, two)\nmore", "\nlast()"
  local pretty = pretty_with(4, 4)
  pretty[10], pretty[12] = ")\nmore", "\nlast()"
  t.eq(table.concat(run("undo"), "\n"), table.concat(ugly, "\n"))
  t.eq(table.concat(run("undo redo"), "\n"), table.concat(pretty, "\n"))
end)

t.test("a line really deleted is refused, through a format and a deletion after it", function ()
  local a = interrupted(A, "@@ replace lines 1-1 # n\nlocal z = 1", "@@ after line 2 # n\nno\n@@ replace lines 3-3 # n\nno\n@@ after line 4 # n\nnew\n", function (buf)
    format(buf, { "local z = 1", "local c = 3", "  local d = 4", "return a" })
    vim.cmd("silent 2delete")
  end)
  t.eq(h.lines(a), { "local z = 1", "  local d = 4", "new", "return a" })
  t.eq(h.notified, { { level = "warn", msg = "✗ after line 2: line 2 isn't in a.lua\n✗ lines 3-3: lines 3-3 aren't all in a.lua" } })
end)

t.test("undoing a deletion brings the line back, from before the run too", function ()
  local a = interrupted(A, "@@ replace lines 1-1 # n\nlocal z = 1", "@@ after line 2 # n\nnew\n@@ after line 4 # n\nmore\n", function ()
    vim.cmd("silent 2delete | silent undo")
  end)
  t.eq(h.lines(a), { "local z = 1", "local x = 1", "new", "local c = 3", "local d = 4", "more", "return a" })
  local b = interrupted(A, "@@ replace lines 5-5 # n\nreturn b", "@@ after line 4 # n\nnew\n@@ after line 2 # n\nno\n", function () vim.cmd("silent undo | silent undo") end, function (buf)
    vim.api.nvim_buf_set_lines(buf, 1, 1, false, { "typed" })
    vim.cmd("let &l:undolevels = &l:undolevels")
  end)
  t.eq(h.lines(b), { "local a = 1", "local x = 1", "local c = 3", "new", "local d = 4", "return a" })
  t.eq(h.notified, { { level = "warn", msg = "✗ after line 2: line 2 isn't in a.lua" } })
end)

t.test("lines the user adds above, moves or sorts keep their numbers", function ()
  local a = interrupted(A, "@@ replace lines 5-5 # n\nreturn b", "@@ after line 2 # n\nnew\n@@ replace lines 4-4 # n\nd()\n", function (buf)
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- mine", "-- mine too" })
    vim.cmd("silent 4move 2")
    format(buf, { "-- mine", "-- mine too", "local x = 1", "local c = 3", "local a = 1", "local d = 4", "return b" })
  end)
  t.eq(h.lines(a), { "-- mine", "-- mine too", "local x = 1", "new", "local c = 3", "local a = 1", "d()", "return b" })
end)

t.test("lines the user pasted over are refused, whatever is there now", function ()
  ---@param pasted string[]
  local function case(pasted)
    h.notified = {}
    local a = interrupted(A, "@@ replace lines 5-5 # n\nreturn b", "@@ after line 3 # n\nno\n@@ replace lines 2-2 # n\nno\n", function (buf)
      vim.api.nvim_buf_set_lines(buf, 1, 4, false, pasted)
    end)
    t.eq(h.lines(a), vim.iter({ "local a = 1", pasted, "return b" }):flatten():totable())
    t.eq(h.notified, { { level = "warn", msg = "✗ after line 3: line 3 isn't in a.lua\n✗ lines 2-2: lines 2-2 aren't all in a.lua" } })
  end
  case({ "for i = 1, 10 do", "  print(i)", "end", "print('done')" })
  case({ "print(1)", "print(2)", "print(3)" })
  case({ "typed" })
  case({ "local eps = require('eps')", "local zeta = require('zeta')", "local eta = require('eta')" })
end)

t.test("undoing or redoing puts the selection, the cursor and the block being written back", function ()
  local first, rest = "@@ replace lines 5-5 # n\nreturn b", " + 1\n@@ selection # n\nnew\n"
  local spaced = { "local a = 1", "", "local x = 1", "", "local c = 3", "", "local d = 4", "return b" }
  ---@param steps string
  ---@return string[]
  local function run(steps)
    return h.lines(interrupted(A, first, "x" .. rest, function (buf)
      format(buf, spaced)
      vim.cmd(steps)
    end, function () h.select(2, 3) end))
  end
  t.eq(run("silent undo"), { "local a = 1", "new", "local d = 4", "return b", "x + 1" })
  t.eq(run("silent undo | silent redo"), { "local a = 1", "", "new", "", "local d = 4", "return b", "x + 1" })
  local a = interrupted(A, first, "@@ cursor # n\nd = \n", function () vim.cmd("silent 1,2delete | silent undo") end, function () h.cursor(2, 10) end)
  t.eq(h.lines(a)[2], "local x = d = 1")
end)

t.test("two formats in a row, or an undo past the start and an edit, lose nothing", function ()
  local a = interrupted(A, "@@ replace lines 2-2 # n\nlocal x = f(1, 2", ", 3)\n@@ after line 3 # n\nnew\n", function (buf)
    format(buf, { "", "", "local a = 1", "local x = f(1, 2", "local c = 3", "local d = 4", "return a" })
    vim.cmd("let &l:undolevels = &l:undolevels")
    format(buf, { "local a = 1", "local x = f(1, 2", "local c = 3", "local d = 4", "return a" })
  end)
  t.eq(vim.list_slice(h.lines(a), 1, 5), { "local a = 1", "local x = f(1, 2", ", 3)", "local c = 3", "new" })
  a = interrupted(A, "@@ replace lines 7-7 # n\nreturn b", "@@ selection # n\nnew\n@@ after line 5 # n\nlast\n", function (buf)
    vim.cmd("silent undo | silent undo")
    vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "-- mine" })
  end, function (buf)
    format(buf, { "", "", "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return a" })
    vim.cmd("let &l:undolevels = &l:undolevels")
    h.select(4, 5)
  end)
  t.eq(h.lines(a), { "-- mine", "local a = 1", "new", "last", "local d = 4", "return a" })
end)

t.test("the quickfix list has where code is after a format that came last", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", { text = "@@ after line 4 # nnn\nlocal y = 2\n", after = { { name = "Grep", input = { pattern = "y" } } }, pause = 11 })
  format(a, { "local a = 1", "", "local x = 1", "local c = 3", "local d = 4", "local y = 2", "return a" })
  h.resume()
  t.eq(vim.tbl_map(function (i) return i.lnum end, vim.fn.getqflist()), { 6 })
end)

t.test("sorted lines keep their numbers, and a joined one isn't replaced on its own", function ()
  local requires = { "local c = require 'c'", "local b = require 'b'", "local a = require 'a'", "f()", "return a" }
  local rest = "@@ after line 1 # n\nnew\n@@ replace lines 3-3 # n\nA\n@@ replace lines 4-4 # n\ng()\n@@ after line 4 # n\nh()\n"
  local a = interrupted(requires, "@@ after line 5 # n\nlast()", rest, function () vim.cmd("1,3sort | 4join") end)
  t.eq(h.lines(a), { "A", "local b = require 'b'", "local c = require 'c'", "new", "f() return a", "h()", "last()" })
  t.eq(h.message(1), "✗ lines 4-4: lines 4-4 are mixed with others in a.lua now")
end)

---@param lines string[]
---@param first integer
---@param last  integer
---@param text  string
---@return string[]
local function with(lines, first, last, text)
  local out = vim.list_slice(lines, 1, first - 1)
  table.insert(out, text)
  return vim.list_extend(out, lines, last + 1)
end

t.test("each line sorted, shuffled or moved is replaced where it went or refused", function ()
  math.randomseed(1)
  local names = { "alpha", "beta", "gamma", "delta", "eps", "zeta", "eta", "theta", "iota", "kappa" }
  local kinds = { "local NAME = require('NAME')", "import { NAME } from './NAME'", "use crate::NAME::NAME;" }
  ---@param list string[]
  ---@param first integer
  ---@param last  integer
  local function shuffle(list, first, last)
    for i = last, first + 1, -1 do
      local j = math.random(first, i)
      list[i], list[j] = list[j], list[i]
    end
  end
  for case = 1, 90 do
    shuffle(names, 1, #names)
    local count, kind = math.random(3, 8), h.must(kinds[case % 3 + 1], "no kind")
    local lines = { "-- head" }
    for i = 1, count do table.insert(lines, (kind:gsub("NAME", h.must(names[i], "no name")))) end
    vim.list_extend(lines, { "", "return 1" })
    local at, how = math.random(2, count + 1), ({ "sort", "move", "shuffle", "delete" })[case % 4 + 1]
    local before ---@type string[]
    local a = interrupted(lines, ("@@ after line %d # n\nlast()"):format(#lines), ("@@ replace lines %d-%d # n\nnew\n"):format(at, at), function (buf)
      if how == "sort" then
        vim.cmd(("silent 2,%dsort"):format(count + 1))
      elseif how == "move" then
        vim.cmd(("silent %dmove %d"):format(math.random(2, count + 1), math.random(1, count + 1)))
      else
        local now = h.lines(buf)
        shuffle(now, 2, count + 1)
        if how == "delete" then table.remove(now, h.index_of(now, h.must(lines[at], "no line"))) end
        format(buf, now)
      end
      before = h.lines(buf)
    end)
    local row = how ~= "delete" and h.index_of(before, h.must(lines[at], "no line")) or nil
    t.eq(h.lines(a), row and with(before, row, row, "new") or before, ("case %d: %s"):format(case, how))
    t.eq(h.notified[1] and h.message(1), not row and ("✗ lines %d-%d: lines %d-%d aren't all in a.lua"):format(at, at, at, at) or nil)
    h.notified = {}
  end
end)

local TWO = {
  "local M = {}", "function M.a(x)", "  if x then", "    return x", "  end", "end", "function M.b(y)", "  if y then", "    return y", "  end", "end", "return M"
}

t.test("a function moved up or down keeps every line's number, equal ones too", function ()
  local swapped = vim.list_extend(vim.list_slice(TWO, 1, 1), vim.list_slice(TWO, 7, 11))
  vim.list_extend(swapped, vim.list_slice(TWO, 2, 6))
  vim.list_extend(swapped, { "return M", "last()" })
  for _, move in ipairs({ "2,6move 11", "7,11move 1" }) do
    for at = 2, 11 do
      local a = interrupted(TWO, FIRST, ("@@ replace lines %d-%d # n\nnew\n"):format(at, at), function () vim.cmd("silent " .. move) end)
      local row = at < 7 and at + 5 or at - 5
      t.eq(h.lines(a), with(swapped, row, row, "new"), ("%s, line %d"):format(move, at))
    end
  end
  t.eq(h.notified, {})
end)

t.test("one of several equal lines that nothing tells apart is refused", function ()
  local a = interrupted({ "f()", "c()", "f()", "a()", "return 1" }, "@@ after line 5 # n\nlast()", "@@ replace lines 1-1 # n\nno\n@@ replace lines 3-3 # n\nno\n", function ()
    vim.cmd("silent 1,4sort")
  end)
  t.eq(h.lines(a), { "a()", "c()", "f()", "f()", "return 1", "last()" })
  t.eq(h.message(1), "✗ lines 1-1: lines 1-1 aren't all in a.lua\n✗ lines 3-3: lines 3-3 aren't all in a.lua")
end)

t.test("equal lines between ones a formatter changed keep their numbers", function ()
  local quoted = { "f('a') {", "g('b')", "}", "f('c') {", "g('d')", "}", "f('e') {", "g('f')", "}" }
  for _, at in ipairs({ 3, 6, 9 }) do
    local before ---@type string[]
    local a = interrupted(quoted, "@@ after line 9 # n\nlast()", ("@@ replace lines %d-%d # n\nnew\n"):format(at, at), function (buf)
      before = vim.tbl_map(function (l) return (l:gsub("'", '"')) end, h.lines(buf))
      format(buf, before)
    end)
    t.eq(h.lines(a), with(before, at, at, "new"))
  end
end)

t.test("a line goes by its own text, or that of the lines next to it", function ()
  ---@param old  string[]
  ---@param new  string[]
  ---@param want string by line, the ones it is now, "-" for gone, ">" for between that one and the one above it
  local function case(old, new, want)
    local by = moved.by({ first = 0, old = old, new = new, lined = false, whole = true })
    local out = {}
    for row = 0, #old - 1 do
      local first, stop = by:row(row)
      local rows = first and stop and (stop > first + 1 and first + 1 .. "-" .. stop or (first == stop and ">" or "") .. first + 1)
      table.insert(out, rows or "-")
    end
    t.eq(table.concat(out, " "), want, table.concat(old, "|"))
  end
  case({ "f()", "a", "f()", "b" }, { "x", "f()", "a", "y", "f()", "b" }, "2 3 5 6")
  case({ "a", "f()", "z()", "f()", "b" }, { "a", "f()", "b" }, "1 - - - 3")
  case({ "f(4)", "f(2)", "f(2)", "f(4)" }, { "f(2)", "f(2)", "f(4)", "f(4)" }, "- - - -")
  case({ "a", "local eps = require('eps')", "b" }, { "a", "local zeta = require('zeta')", "b" }, "1 - 3")
  case({ "a", "f(x)", "b" }, { "a", "for i = 1, limit do print(f(x)) end", "b" }, "1 - 3")
  case({ "a", "f(x)", "b" }, { "a", "f(x, y)", "b" }, "1 2 3")
  case({ "a", "b", "", "c", "d" }, { "a", "p", "q", "d" }, "1 - - - 4")
  case({ "a", "b", "", "d" }, { "a", "d" }, "1 - >2 2")
  case({ "", "a" }, { "", "", "a" }, "1 3")
  case({ "", "b", "" }, { "", "", "b" }, "1 3 >4")
  case({ "a", "f()", "", "f()" }, { "f()", "", "a" }, "3 - - -")
  case({ "end", "f('a')", "h('c')", "end", "f('a')" }, { 'f("a")', "end", 'h("c")', "end", 'f("a")' }, "- 1 3 4 5")
  local copied = { "f()", "x()", "", "y()", "end", "f()", "x()", "", "y()", "end" }
  local tidy = { "f()", "x()", "y()", "end", "f()", "x()", "y()", "end" }
  case(copied, tidy, "1 2 >3 3 4 5 6 >7 7 8")
  case({ "if (a) { b() }", "c()", "}", "d()" }, { "if (a) {", "  b();", "}", "c();", "}", "d();" }, "1-3 4 5 6")
  case({ "if a then b() end", "c('')", "end", "d('')" }, { "if a then", "  b()", "end", 'c("")', "end", 'd("")' }, "1-3 4 5 6")
  case({ "if (a) { b(); }", "c()", "}", "d()" }, { "if (a) {", "  b()", "}", "c();", "}", "d();" }, "- 4 5 6")
  case({ "x = 1;", "y = 2" }, { "x = 1", "y = 2;" }, "1 2")
  case({ "x = 1;", "y;" }, { "x = 1", "y;" }, "1 2")
end)

t.test("a line a formatter split is replaced with its closing line, whatever changed around it", function ()
  local old = { "function f(a) {", "  if (a) { return 1 }", "  foo(a)", "}", "bar(a)" }
  local new = { "function f(a) {", "  if (a) {", "    return 1;", "  }", "  foo(a);", "}", "bar(a);", "last()" }
  local a = interrupted(old, "@@ after line 5 # n\nlast()", "@@ replace lines 2-2 # n\nnew\n", function (buf) format(buf, new) end)
  t.eq(h.lines(a), { "function f(a) {", "new", "  foo(a);", "}", "bar(a);", "last()" })
  t.eq(h.notified, {})
end)

t.test("a line moved and then edited in one go is still found", function ()
  local a = interrupted(A, "@@ replace lines 5-5 # n\nreturn b", "@@ replace lines 2-2 # n\nx()\n@@ replace lines 4-4 # n\nd()\n", function ()
    vim.cmd("silent 2move 3 | silent 1delete")
  end)
  t.eq(h.lines(a), { "local c = 3", "x()", "d()", "return b" })
end)

t.test("lines copied in an edit that isn't a move keep the numbers of the rest", function ()
  ---@param change fun(buf: integer)
  ---@param want   string[]
  local function case(change, want)
    h.notified = {}
    local a = interrupted(A, "@@ replace lines 5-5 # n\nreturn b", "@@ after line 3 # n\nnew\n", change)
    t.eq(h.lines(a), want)
  end
  case(function (buf)
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "p()", "q()" })
    vim.api.nvim_buf_set_lines(buf, 6, 6, false, { "local x = 1" })
    vim.api.nvim_buf_set_lines(buf, 2, 3, false, {})
  end, { "p()", "q()", "local c = 3", "new", "local d = 4", "return b", "local x = 1" })
  t.eq(h.notified, {})
  case(function (buf)
    vim.api.nvim_buf_set_lines(buf, 5, 5, false, { "local x = 1" })
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "p()", "q()" })
  end, { "local a = 1", "p()", "q()", "local c = 3", "new", "local d = 4", "return b", "local x = 1" })
  t.eq(h.notified, {})
  case(function (buf)
    vim.api.nvim_buf_set_lines(buf, 5, 5, false, { "local x = 1" })
    vim.api.nvim_buf_set_lines(buf, 2, 3, false, {})
  end, { "local a = 1", "local x = 1", "local d = 4", "return b", "local x = 1" })
  t.eq(h.message(1), "✗ after line 3: line 3 isn't in a.lua")
end)

t.test("a range with a line moved into it isn't replaced", function ()
  local a = interrupted(A, "@@ replace lines 5-5 # n\nreturn b", "@@ replace lines 1-2 # n\nno\n", function () vim.cmd("silent 4move 1") end)
  t.eq(h.lines(a), { "local a = 1", "local d = 4", "local x = 1", "local c = 3", "return b" })
  t.eq(h.message(1), "✗ lines 1-2: lines 1-2 are mixed with others in a.lua now")
end)

t.test("a block in another file closed meanwhile is refused, and the rest goes on", function ()
  h.file("b.lua", A)
  local a = h.open("a.lua", { "x" })
  h.run("generate", "x", { text = "@@ replace lines 1-1 of b.lua # nnn\nlocal z = 1\n@@ after line 2 of b.lua # n\nno\n@@ after line 1 # n\nown\n", pause = 9 })
  vim.cmd("silent bdelete! b.lua")
  h.resume()
  t.eq(h.lines(a), { "x", "own" })
  t.eq(h.message(1), "✗ b.lua lines 1-1: where it was being written is gone, so the rest was left out\n✗ b.lua after line 2: line 2 isn't in b.lua")
end)

t.test("another file wiped while claude writes to it doesn't stop the reply", function ()
  h.file("b.lua", A)
  local a = h.open("a.lua", { "x" })
  h.run("generate", "x", { text = "@@ replace lines 1-1 of b.lua # nnn\nlocal z = 1\n@@ after line 1 # n\nown\n", pause = 9 })
  vim.cmd("silent bwipeout! b.lua")
  h.resume()
  t.eq(h.lines(a), { "x", "own" })
  t.eq(#h.notified, 1)
  t.eq(h.message(1), "✗ b.lua lines 1-1: where it was being written is gone, so the rest was left out")
end)

t.test("an undo tells whether the cursor's line is gone as it did then", function ()
  ---@param steps string
  ---@return string[]
  local function run(steps)
    return h.lines(interrupted(A, "@@ replace lines 5-5 # n\nreturn b", "@@ cursor # n\nnew\n", function ()
      for _, step in ipairs(vim.split(steps, "|")) do
        vim.cmd("silent " .. step)
        vim.cmd("let &l:undolevels = &l:undolevels")
        h.flush()
      end
    end, function () h.cursor(2, 6) end))
  end
  t.eq(run("2delete|undo"), { "local a = 1", "local newx = 1", "local c = 3", "local d = 4", "return b" })
  t.eq(run("2delete|1,2delete|undo"), { "local a = 1", "new", "local c = 3", "local d = 4", "return b" })
end)

t.test("the progress marker follows its line through a format", function ()
  local lines ---@type integer[]
  interrupted(A, "@@ after line 2 # n\nnew", "\n", function (buf)
    format(buf, { "", "", "local a = 1", "local x = 1", "new", "local c = 3", "local d = 4", "return a" })
    vim.wait(400, function ()
      lines = {}
      for _, m in ipairs(h.extmarks(buf, -1)) do
        if vim.inspect(m[4].virt_text):find("claude writing", 1, true) then table.insert(lines, m[2] + 1) end
      end
      return lines[1] == 5
    end)
  end)
  t.eq(lines, { 5 })
end)

t.test("a block at the cursor gets a line of its own once the user deleted the cursor's", function ()
  local a = interrupted(A, "@@ replace lines 5-5 # n\nreturn b", "@@ cursor # n\nnew\n", function () vim.cmd("silent 2delete") end, function () h.cursor(2) end)
  t.eq(h.lines(a), { "local a = 1", "new", "local c = 3", "local d = 4", "return b" })
end)

for name, case in pairs({
  ["a blank line"] = { lines = { "one", "", "two" }, col = 0, take = "new\nnewer\n", want = { "one", "new", "newer", "cur", "two" } },
  ["a line it is inside"] = { lines = { "one", "a = b", "two" }, col = 4, take = "new\n", want = { "one", "new", "cur", "two" } },
  ["a deleted line"] = { lines = { "one", "a = b", "two" }, col = 0, take = "", want = { "one", "cur", "two" } }
}) do
  t.test("a block at the cursor goes below the one that replaced its line: " .. name, function ()
    local a = h.open("a.lua", case.lines)
    h.cursor(2, case.col)
    h.run("generate", "x", "@@ replace lines 2-2 # n\n" .. case.take .. "@@ cursor # n\ncur\n")
    t.eq({ h.lines(a), h.notified }, { case.want, {} })
    hunks.decline_all()
    t.eq(h.lines(a), case.lines)
  end)
end

t.test("blocks below one that took the cursor's line keep the reply's order", function ()
  local after, cursor = "@@ after line 2 # n\naft\n", "@@ cursor # n\ncur\n"
  for want, rest in pairs({ ["one new aft cur two"] = after .. cursor, ["one new cur aft two"] = cursor .. after }) do
    local a = h.open("a.lua", { "one", "", "two" })
    h.cursor(2)
    h.run("generate", "x", "@@ replace lines 2-2 # n\nnew\n" .. rest)
    t.eq(table.concat(h.lines(a), " "), want)
    hunks.decline_all()
    t.eq(h.lines(a), { "one", "", "two" })
  end
end)

t.test("blocks go where one was whose code the user deleted", function ()
  local lines = { "one", "x", "three", "four", "five" }
  local first = "@@ replace lines 2-2 # n\nnew\n@@ after line 5 # n\nlast"
  for rest, want in pairs({
    ["@@ cursor # n\ncur\n"] = "one cur three four five last",
    ["@@ after line 2 # n\naft\n"] = "one aft three four five last",
    ["@@ replace lines 3-3 # n\n3\n"] = "one 3 four five last"
  }) do
    local a = interrupted(lines, first, rest, function () vim.cmd("silent 2delete") end, function () h.cursor(2) end)
    t.eq({ table.concat(h.lines(a), " "), h.notified }, { want, {} })
  end
end)

t.test("the block being written goes on where it was after a format", function ()
  local a = interrupted(A, "@@ replace lines 2-2 # n\nif x then   y( 1 )", "z()\n@@ after line 3 # n\nnew\n", function (buf)
    format(buf, { "local a = 1", "if x then", "  y(1),", "end", "", "local c = 3", "local d = 4", "return a" })
  end)
  t.eq(h.lines(a), { "local a = 1", "if x then", "  y(1),", "z()", "end", "", "local c = 3", "new", "local d = 4", "return a" })
end)

t.test("the selection and the cursor stay where they are through a format", function ()
  local first = "@@ replace lines 13-13 # n\nreturn N"
  local now = vim.list_extend(vim.list_slice(PRETTY, 1, 12), { "return N" })
  local a = interrupted(UGLY, first, "@@ selection # n\nnew\n", function (buf) format(buf, now) end, function () h.select(8, 10) end)
  t.eq(h.lines(a), vim.list_extend(vim.list_slice(pretty_with(7, 11), 1, 8), { "return N" }), "selection")
  a = interrupted(UGLY, first, "@@ cursor # n\n-\n", function (buf) format(buf, now) end, function () h.cursor(5, 13) end)
  t.eq(h.lines(a)[4], "  return -x + 1", "cursor")
  a = interrupted(UGLY, first, "@@ cursor # n\nnew\n", function (buf) format(buf, now) end, function () h.cursor(3) end)
  t.eq(vim.list_slice(h.lines(a), 1, 4), { "local M = {}", "", "new", "function M.a(x)" }, "cursor on a blank line that went")
  a = interrupted(UGLY, first, "@@ cursor # n\nnew\n", function (buf)
    for _ = 1, 2 do
      format(buf, now)
      vim.cmd("let &l:undolevels = &l:undolevels")
    end
  end, function () h.cursor(3) end)
  t.eq(vim.list_slice(h.lines(a), 1, 4), { "local M = {}", "", "new", "function M.a(x)" }, "and a second format")
end)

t.test("blocks around deleted lines and written code keep their order through a format", function ()
  local a = interrupted(A, "@@ replace lines 2-3 # n\n@@ after line 4 # n\nafter 4", "@@ after line 3 # n\nafter 3\n@@ after line 4 # n\nmore\n", function (buf)
    format(buf, { "local a = 1 ", "  local d = 4", "  after 4", "return a" })
  end)
  t.eq(h.lines(a), { "local a = 1 ", "after 3", "  local d = 4", "  after 4", "more", "return a" })
  t.eq(h.notified, {})
end)

t.test("another file claude writes to may be formatted, undone or reloaded meanwhile", function ()
  ---@param meanwhile fun(b: integer)
  ---@param want      string[]
  local function case(meanwhile, want)
    h.file("b.lua", UGLY)
    interrupted({ "x" }, "@@ after line 1 of b.lua # n\none", "@@ replace lines 5-5 of b.lua # n\nnew\n", function ()
      local b = vim.fn.bufnr("b.lua")
      vim.api.nvim_buf_call(b, function ()
        vim.cmd("let &l:undolevels = &l:undolevels")
        meanwhile(b)
      end)
    end)
    t.eq(h.lines(vim.fn.bufnr("b.lua")), want)
    for _, n in ipairs(h.notified) do t.ok(n.msg:find("was reloaded", 1, true), n.msg) end
  end
  local pretty = pretty_with(4, 4)
  table.insert(pretty, 2, "one")
  local ugly = vim.deepcopy(UGLY)
  ugly[5] = "new"
  table.insert(ugly, 2, "one")
  ---@param b integer
  local function formats(b) format(b, vim.list_extend({ PRETTY[1], "one" }, PRETTY, 2)) end
  case(formats, pretty)
  case(function (b)
    formats(b)
    vim.cmd("silent undo")
  end, ugly)
  table.remove(ugly, 2)
  case(function ()
    h.file("b.lua", UGLY)
    vim.cmd("silent edit!")
  end, ugly)
  case(function ()
    h.file("b.lua", vim.list_extend({ "-- new" }, UGLY))
    vim.cmd("silent edit!")
  end, vim.list_extend({ "-- new" }, ugly))
  case(function ()
    vim.cmd("silent write")
    h.file("b.lua", vim.list_extend({ "-- new", "-- newer" }, UGLY))
    vim.cmd("silent checktime")
  end, vim.list_extend({ "-- new", "-- newer" }, ugly))
end)
