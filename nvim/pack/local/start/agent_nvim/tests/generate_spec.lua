local t = require("t")
local h = require("helpers")
local hunks = require("agent.generate.hunks")
local generate = require("agent.generate")
local keys = require("agent.config").generate.keys

local A = { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return a" }
local B = { "print('hi')", "return 2" }
local HINT = ("%s accept · %s decline"):format(keys.accept, keys.decline)

---@param buf integer
---@return string[]
local function notes_of(buf)
  return vim.tbl_map(function (p) return table.concat(p.hunk.notes, " · ") end, hunks.pending(buf))
end

---@param buf integer
---@return vim.api.keyset.get_extmark_item[]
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
  hunks.accept_all(b)
  t.eq(h.lines(b), { "print('hello there')", "return 2" })
  t.eq(#hunks.all(), 0)
end)

t.test("decline-all restores exact contents", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "more", "@@ replace lines 1-1 # one\nlocal a = 10\n@@ replace lines 4-5 # two\nlocal d = 40\nreturn d\n")
  t.eq(#hunks.pending(a), 2)
  hunks.decline_all(a)
  t.eq(h.lines(a), A)
  t.eq(#hunks.all(), 0)
end)

t.test("a deletion next to a lines hunk", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "tidy", "@@ replace lines 2-2 # drop the unused local\n@@ replace lines 4-4 # rename d\nlocal e = 4\n")
  t.eq(h.lines(a), { "local a = 1", "local c = 3", "local e = 4", "return a" })
  local pending = hunks.pending(a)
  t.eq(vim.tbl_map(function (p) return p.hunk.kind end, pending), { "deletion", "lines" })
  t.ok(vim.tbl_contains(h.virt_lines(a), "local x = 1 drop the unused local"), "deletion note missing from its virt line")
  h.cursor(3)
  hunks.decline(a)
  t.eq(h.lines(a), { "local a = 1", "local c = 3", "local d = 4", "return a" })
  hunks.decline_all(a)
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
  t.eq({ changed[1][2], changed[1][3], changed[1][4].end_col }, { 1, 6, 7 })
  local virt = h.marks(a)[1][4].virt_lines[1]
  t.eq(virt, {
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
  t.eq({ changed[1][3], changed[1][4].end_col }, { 6, 7 })
  t.eq(h.marks(a)[1][4].virt_lines[1], {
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
  hunks.decline_all(a)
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
  hunks.decline_all(a)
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
  local opts
  h.replace(Snacks, "picker", { pick = function (o) opts = o end })
  require("agent.generate.picker").open()
  local items = opts.finder()
  t.eq(#items, 1)
  t.ok(items[1].text:find("rename x", 1, true), "note missing from item text")
  local shown = vim.tbl_map(function (c) return c[1] end, opts.format(items[1]))
  t.eq(shown[#shown], " rename x")
  t.eq(items[1].buf, a)
end)

t.test("the cursor is tagged in the file and stated after it", function ()
  h.open("a.lua", A)
  h.cursor(2, 6)
  h.run("generate", "two", "@@ cursor # two\ny")
  local sent = h.sent[#h.sent]
  t.ok(sent:find("\n2\tlocal <cursor/>x = 1\n", 1, true), "cursor tag missing")
  t.ok(sent:find('\nCursor: line 2, column 7 (before "x = 1")\n', 1, true), "cursor line missing")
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
  local argv = h.argv[#h.argv]
  local system = argv[assert(vim.fn.index(argv, "--system-prompt")) + 2]
  t.ok(system:find("a note, which is required", 1, true), "notes aren't required")
  t.ok(system:find("The note is never part of the code", 1, true), "notes may leak into code")
  t.ok(system:find("Lines above N and below M stay, so never repeat them", 1, true), "replace-lines rule missing")
end)

t.test("an unreadable header is a failed step and its text is dropped", function ()
  local steps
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
  local first = assert(vim.fn.index(lines, "## Steps")) + 3
  local last = assert(vim.fn.index(lines, "## Reply")) - 1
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
  t.eq(h.notified[1].msg, "✗ new file c.lua: c.lua was already created by this reply")
end)

t.test("a new file after an append that created it is refused", function ()
  h.open("a.lua", A)
  h.run("generate", "x", "@@ end of c.lua # one\nlocal c = 1\n@@ new file c.lua # again\nlocal c = 2\n")
  t.eq(#hunks.pending(vim.fn.bufnr("c.lua")), 1)
  t.eq(h.notified[1].msg, "✗ new file c.lua: c.lua was already created by this reply")
end)

t.test("a new file for a file that existed appends to it", function ()
  h.file("b.lua", B)
  h.open("a.lua", A)
  h.run("generate", "x", "@@ new file b.lua # more\nlocal z = 1\n")
  local b = vim.fn.bufnr("b.lua")
  t.eq(h.lines(b), { "print('hi')", "return 2", "local z = 1" })
  t.eq(#hunks.pending(b), 1)
  t.eq(h.notified, {})
end)

t.test("a clean run shows no notification while running or after", function ()
  local panel = 0
  h.replace(Snacks.notifier, "notify", function () panel = panel + 1 end)
  local a = h.open("a.lua", A)
  h.run("generate", "x", {
    text = "@@ replace lines 2-2 # one\nlocal y = 1\n@@ replace lines 4-4 # two\nlocal e = 4\n",
    pause = 8,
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
