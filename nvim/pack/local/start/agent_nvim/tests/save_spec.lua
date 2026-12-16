local t = require("t")
local h = require("helpers")
local hunks = require("agent.generate.hunks")
local keys = require("agent.config").generate.keys

local A = { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return a" }
local B = { "print('hi')", "return 2" }
local A_RENAMED = { "local a = 1", "local y = 1", "local c = 3", "local d = 4", "return a" }
local B_GREETED = { "print('hello there')", "return 2" }

local TWO_FILES = table.concat({
  "@@ replace lines 2-2 # rename x to y",
  "local y = 1",
  "@@ replace lines 1-1 of b.lua # greet politely",
  "print('hello there')",
  ""
}, "\n")

local TWO_HUNKS = "@@ replace lines 2-2 # one\nlocal y = 1\n@@ replace lines 4-4 # two\nlocal e = 4\n"

---@param buf integer
---@return string[]
local function on_disk(buf)
  return vim.fn.readfile(vim.api.nvim_buf_get_name(buf))
end

---@param name string
---@return boolean
local function exists(name)
  return vim.uv.fs_stat(vim.fs.joinpath(vim.fn.getcwd(), name)) ~= nil
end

---@return string[]
local function messages()
  return vim.tbl_map(function (n) return n.msg end, h.notified)
end

---@return integer a, integer b
local function two_files()
  h.file("b.lua", B)
  local a = h.open("a.lua", A)
  h.run("generate", "rename", TWO_FILES)
  return a, vim.fn.bufnr("b.lua")
end

t.test("accept-all saves every buffer it empties", function ()
  local a, b = two_files()
  t.eq({ on_disk(a), on_disk(b) }, { A, B }, "saved before accepting")
  hunks.accept_all()
  t.eq({ on_disk(a), on_disk(b) }, { A_RENAMED, B_GREETED })
  t.eq({ vim.bo[a].modified, vim.bo[b].modified }, { false, false })
  t.eq(#hunks.all(), 0)
end)

t.test("decline-all restores and saves every buffer, and discards a file claude created", function ()
  local a, b = two_files()
  h.run("generate", "more", "@@ new file sub/c.lua # new\nlocal c = 1\n")
  t.ok(vim.fn.bufnr("sub/c.lua") > 0, "no buffer for the new file")
  hunks.decline_all()
  t.eq({ h.lines(a), h.lines(b) }, { A, B })
  t.eq({ on_disk(a), on_disk(b) }, { A, B })
  t.eq({ vim.bo[a].modified, vim.bo[b].modified }, { false, false })
  t.eq(vim.fn.bufnr("sub/c.lua"), -1, "the new file's buffer is still there")
  t.ok(not exists("sub/c.lua"), "the new file was written")
  t.eq(#hunks.all(), 0)
end)

t.test("accepting a file claude created writes it, making its directory", function ()
  h.open("a.lua", A)
  h.run("generate", "new", "@@ new file deep/er/c.lua # new\nlocal c = 1\n")
  t.ok(not exists("deep/er/c.lua"), "written before accepting")
  hunks.accept_all()
  t.eq(vim.fn.readfile("deep/er/c.lua"), { "local c = 1" })
end)

t.test("a buffer with unsaved edits before the run isn't saved, and says so once", function ()
  local a = h.open("a.lua", A)
  vim.api.nvim_buf_set_lines(a, 0, 1, false, { "local a = 100" })
  h.run("generate", "two", TWO_HUNKS)
  hunks.accept_all()
  t.eq(on_disk(a), A)
  t.ok(vim.bo[a].modified, "the buffer lost its unsaved edits")
  t.eq(messages(), { "a.lua had unsaved edits before claude touched it, so it wasn't saved" })
end)

t.test("a later run into a buffer with pending hunks keeps the first run's origin", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "one", "@@ replace lines 2-2 # one\nlocal y = 1\n")
  h.cursor(1)
  h.run("generate", "two", "@@ replace lines 4-4 # two\nlocal e = 4\n")
  hunks.accept_all()
  t.eq(on_disk(a), { "local a = 1", "local y = 1", "local c = 3", "local e = 4", "return a" })
  t.eq(h.notified, {})
end)

t.test("accepting hunk by hunk saves only once the last is resolved", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "two", TWO_HUNKS)
  h.cursor(2)
  hunks.accept(a)
  t.eq(on_disk(a), A)
  t.ok(vim.bo[a].modified, "saved with a hunk still pending")
  h.cursor(4)
  hunks.accept(a)
  t.eq(on_disk(a), { "local a = 1", "local y = 1", "local c = 3", "local e = 4", "return a" })
end)

t.test("declining one hunk and accepting the other saves the mix", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "two", TWO_HUNKS)
  h.cursor(2)
  hunks.decline(a)
  t.eq(on_disk(a), A)
  h.cursor(4)
  hunks.accept(a)
  t.eq(on_disk(a), { "local a = 1", "local x = 1", "local c = 3", "local e = 4", "return a" })
end)

---@return table opts the options the picker was opened with
local function open_picker()
  local opts
  h.replace(Snacks, "picker", { pick = function (o) opts = o end })
  require("agent.generate.picker").open()
  return opts
end

---@param selected table[]
---@return table
local function fake_picker(selected)
  local p = { closed = false }
  function p.selected() return selected end
  function p.close() p.closed = true end
  function p.find() end
  return p
end

t.test("the picker saves a buffer once it resolves its last hunk", function ()
  local a, b = two_files()
  local opts = open_picker()
  local items = opts.finder()
  local in_a = vim.tbl_filter(function (it) return it.buf == a end, items)
  opts.actions.accept_hunk(fake_picker(in_a))
  t.eq({ on_disk(a), on_disk(b) }, { A_RENAMED, B })
  local picker = fake_picker({})
  opts.actions.decline_all(picker)
  t.eq({ on_disk(b), vim.bo[b].modified, picker.closed }, { B, false, true })
end)

t.test("accept-all leaves a hunk still being written, and its buffer unsaved", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nlocal y = 1\nlocal z = 2\n@@ replace lines 4-4 # two\nlocal e = 4\n", 8)
  hunks.accept_all()
  t.eq(messages(), { "1 hunk still being written" })
  t.eq(on_disk(a), A)
  h.resume()
  t.eq(#hunks.pending(a), 2)
end)

t.test("accept-all and decline-all are global keys, the hunk keys buffer-local", function ()
  require("agent.keymaps").register()
  local a = h.open("a.lua", A)
  h.run("generate", "two", TWO_HUNKS)
  local function map(lhs) return vim.fn.maparg(lhs, "n", false, true) end
  t.eq({ map(keys.accept_all).buffer, map(keys.accept_all).desc }, { 0, "accept all pending changes" })
  t.eq({ map(keys.decline_all).buffer, map(keys.decline_all).desc }, { 0, "decline all pending changes" })
  t.eq({ map(keys.accept).buffer, map(keys.decline).buffer }, { 1, 1 })
  hunks.accept_all()
  t.eq(vim.api.nvim_get_current_buf(), a)
  t.eq({ map(keys.accept), map(keys.decline) }, { {}, {} }, "hunk keys left after the last hunk")
end)

t.test("discarding a created file shown in a window keeps the window", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "new", "@@ new file c.lua # new\nlocal c = 1\n")
  vim.cmd("vsplit c.lua")
  local wins = #vim.api.nvim_list_wins()
  hunks.decline_all()
  t.eq(#vim.api.nvim_list_wins(), wins)
  t.eq(vim.fn.bufnr("c.lua"), -1)
  t.eq(vim.api.nvim_get_current_buf(), a)
end)

---@param buf integer
---@return integer marks hunks drew in the buffer
local function hunk_marks(buf)
  return #h.marks(buf) + #h.decor(buf)
end

---@param buf integer
---@return string? rhs of the buffer's own map on the accept key
local function own_accept(buf)
  return vim.api.nvim_buf_call(buf, function ()
    local m = vim.fn.maparg(keys.accept, "n", false, true)
    return m.buffer == 1 and m.rhs or nil
  end)
end

t.test("unloading a buffer with hunks leaves no marks or hunk keys after it is loaded again", function ()
  local a = h.open("a.lua", A)
  vim.api.nvim_buf_set_keymap(a, "n", keys.accept, ":echo 'mine'<cr>", {})
  h.run("generate", "two", TWO_HUNKS)
  vim.cmd("enew")
  vim.cmd("bunload! " .. a)
  vim.cmd("buffer " .. a)
  t.eq({ hunk_marks(a), #hunks.pending(a), own_accept(a) }, { 0, 0, ":echo 'mine'<cr>" })
  t.eq(vim.api.nvim_buf_call(a, function () return vim.fn.maparg(keys.decline, "n", false, true) end), {})
end)

t.test("reloading a buffer with hunks leaves no marks and gives the user's map back", function ()
  local a = h.open("a.lua", A)
  vim.api.nvim_buf_set_keymap(a, "n", keys.accept, ":echo 'mine'<cr>", {})
  h.run("generate", "two", TWO_HUNKS)
  vim.cmd("edit!")
  t.eq({ hunk_marks(a), #hunks.pending(a), own_accept(a), h.lines(a) }, { 0, 0, ":echo 'mine'<cr>", A })
end)

t.test("accepting writes edits the user made while hunks were pending", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "two", TWO_HUNKS)
  vim.api.nvim_buf_set_lines(a, 4, 5, false, { "return 'mine'" })
  hunks.accept_all()
  t.eq(on_disk(a), { "local a = 1", "local y = 1", "local c = 3", "local e = 4", "return 'mine'" })
  t.eq(h.notified, {})
end)

t.test("a buffer the user opened for a missing file isn't wiped or written on decline", function ()
  local name = "missing.lua"
  vim.cmd.edit(name)
  local n = vim.api.nvim_get_current_buf()
  h.run("generate", "x", "@@ replace lines 1-1 # one\nlocal y = 1\n")
  t.eq(#hunks.pending(n), 1)
  hunks.decline_all()
  t.eq({ vim.api.nvim_buf_is_valid(n), vim.api.nvim_get_current_buf(), h.lines(n), vim.bo[n].modified }, { true, n, { "" }, false })
  t.ok(not exists(name), "the missing file was written")
  t.eq(h.notified, {})
end)

t.test("a new file block into a buffer the user opened for that missing file never wipes it", function ()
  h.open("a.lua", A)
  vim.cmd("split opened.lua")
  local n = vim.api.nvim_get_current_buf()
  vim.cmd("wincmd p")
  h.run("generate", "new", "@@ new file opened.lua # new\nlocal c = 1\n")
  t.eq(h.lines(n), { "local c = 1" })
  hunks.decline_all()
  t.eq({ vim.api.nvim_buf_is_valid(n), h.lines(n), vim.bo[n].modified }, { true, { "" }, false })
  t.ok(not exists("opened.lua"), "the missing file was written")
end)

t.test("a buffer the user opened for a missing file is written on accept", function ()
  vim.cmd.edit("missing_accepted.lua")
  h.run("generate", "x", "@@ replace lines 1-1 # one\nlocal y = 1\n")
  hunks.accept_all()
  t.eq(vim.fn.readfile("missing_accepted.lua"), { "local y = 1" })
end)

t.test("a buffer with unsaved edits the user saved while hunks were pending is saved without a notice", function ()
  local a = h.open("a.lua", A)
  vim.api.nvim_buf_set_lines(a, 0, 1, false, { "local a = 100" })
  h.run("generate", "two", TWO_HUNKS)
  vim.cmd("silent write")
  h.cursor(2)
  hunks.decline(a)
  h.cursor(4)
  hunks.accept(a)
  t.eq(on_disk(a), { "local a = 100", "local x = 1", "local c = 3", "local e = 4", "return a" })
  t.eq({ vim.bo[a].modified, h.notified }, { false, {} })
end)

t.test("a failed save says why in one line and keeps the buffer resolved", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "two", TWO_HUNKS)
  local path = vim.api.nvim_buf_get_name(a)
  vim.fn.setfperm(path, "r--r--r--")
  hunks.accept_all()
  vim.fn.setfperm(path, "rw-r--r--")
  t.eq({ #hunks.all(), vim.bo[a].modified, on_disk(a) }, { 0, true, A })
  t.eq(#h.notified, 1)
  local msg = h.notified[1].msg
  t.ok(msg:match('^couldn\'t save a%.lua: E505: ".*a%.lua" is read%-only %(add ! to override%)$') ~= nil, msg)
end)

t.test("a file changed on disk isn't saved, without asking, and the others are", function ()
  local a, b = two_files()
  local path = vim.api.nvim_buf_get_name(a)
  vim.fn.writefile({ "changed" }, path)
  vim.uv.fs_utime(path, os.time() + 100, os.time() + 100)
  hunks.accept_all()
  t.eq({ on_disk(a), on_disk(b) }, { { "changed" }, B_GREETED })
  t.eq({ vim.bo[a].modified, #hunks.all() }, { true, 0 })
  t.eq(messages(), { "a.lua changed on disk, not saved" })
end)

t.test("a created file that appeared on disk meanwhile isn't overwritten", function ()
  h.open("a.lua", A)
  h.run("generate", "new", "@@ new file appeared.lua # new\nlocal c = 1\n")
  vim.fn.writefile({ "other" }, "appeared.lua")
  hunks.accept_all()
  t.eq(vim.fn.readfile("appeared.lua"), { "other" })
  t.eq(messages(), { "appeared.lua changed on disk, not saved" })
end)

t.test("accept-all and decline-all with nothing pending say so", function ()
  hunks.accept_all()
  hunks.decline_all()
  t.eq(messages(), { "no pending changes", "no pending changes" })
end)

t.test("discarding a created file shown in windows with nothing to go back to makes one empty buffer", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "new", "@@ new file gone.lua # new\nlocal c = 1\n")
  vim.cmd("buffer gone.lua")
  vim.cmd("bwipeout! " .. a)
  vim.cmd("vsplit")
  t.eq(#vim.fn.getbufinfo({ buflisted = 1 }), 1)
  hunks.decline_all()
  local shown = vim.tbl_map(vim.api.nvim_win_get_buf, vim.api.nvim_list_wins())
  t.eq(#vim.fn.getbufinfo({ buflisted = 1 }), 1)
  t.eq(shown[1], shown[2])
  t.eq(vim.fn.bufnr("gone.lua"), -1)
end)
