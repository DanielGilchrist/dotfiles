local t = require("t")
local h = require("helpers")
local store = require("agent.review.store")

local ROOT = "/some/repo"

--- Runs `fn` with an empty place to save in.
---@param what string
---@param fn   fun(path: string) Gets where the review of `ROOT` is saved
local function test(what, fn)
  t.test(what, function ()
    local data = vim.fn.tempname()
    h.replace(vim.fn, "stdpath", function () return data end)
    fn(data .. "/agent_review/v2/%some%repo.json")
  end)
end

---@param path string
---@param text string
local function put(path, text)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local file = h.must(io.open(path, "wb"), "can't write " .. path)
  file:write(text)
  file:close()
end

---@param path string
---@return string
local function text_in(path)
  local file = h.must(io.open(path, "rb"), "no file " .. path)
  local text = file:read("*a")
  file:close()
  return text
end

---@param path string
---@return string where it goes when it is moved out of the way
local function kept(path)
  return vim.fs.dirname(path) .. "/kept/" .. vim.fs.basename(path)
end

---@param path string
---@return string[] names beside the saved review, itself included
local function beside(path)
  local names = {}
  for name in vim.fs.dir(vim.fs.dirname(path)) do names[#names + 1] = name end
  table.sort(names)
  return names
end

---@type agent.review.Saved
local SAVED = {
  base = { kind = "branch", ref = "refs/remotes/origin/main" },
  reviewed = { "a b/\"q\"\n\t.lua", "ü.txt" },
  message = "look\nat this",
  comments = {
    { path = "ü.txt", ft = "", text = "why?", anchor = { kind = "file" } },
    { path = "a.lua", ft = "lua", text = "x\ny", anchor = { kind = "lines", lnum = 3, code = { "\tone \"1\"", "", "\255\n" } } },
    { path = "..a", ft = "lua", text = "x", anchor = { kind = "lines", lnum = 1, code = { "" } } },
    {
      path = "b.lua",
      ft = "lua",
      text = "x",
      anchor = { kind = "lines", lnum = 2, code = { "b" }, around = { before = { "\ta" }, after = {}, alone = true } }
    },
    { path = "c.lua", ft = "lua", text = "x", encoding = "latin1", anchor = { kind = "file" } }
  }
}

---@param fields table
---@return string
local function with(fields)
  local saved = { base = { kind = "working" }, reviewed = {}, comments = {} }
  return vim.json.encode(vim.tbl_extend("force", saved, fields))
end

test("what is saved is read back the same", function ()
  t.eq({ store.write(ROOT, SAVED) }, { true })
  t.eq(store.read(ROOT), { kind = "saved", saved = SAVED })
  for _, base in ipairs({ { kind = "working" }, { kind = "commit", sha = "abc123" } }) do
    local bare = { base = base, reviewed = {}, comments = {} }
    store.write(ROOT, bare)
    t.eq(store.read(ROOT), { kind = "saved", saved = bare })
  end
end)

test("a review is found until it is cleared", function (path)
  t.eq(store.read(ROOT), { kind = "none" })
  t.eq({ store.clear(ROOT) }, { "deleted" })
  store.write(ROOT, SAVED)
  t.eq(beside(path), { "%some%repo.json" })
  t.eq({ store.clear(ROOT) }, { "deleted" })
  t.eq(store.read(ROOT), { kind = "none" })
end)

for step, break_at in pairs({
  ["writing"] = function ()
    local write = vim.uv.fs_write
    h.replace(vim.uv, "fs_write", function (fd, text)
      write(fd, text:sub(1, 20))
      error("killed")
    end)
  end,
  ["flushing"] = function () h.replace(vim.uv, "fs_fsync", function () error("killed") end) end,
  ["replacing the last save"] = function () h.replace(vim.uv, "fs_rename", function () error("killed") end) end
}) do
  test("Neovim dying while " .. step .. " leaves the save before", function ()
    store.write(ROOT, SAVED)
    break_at()
    t.eq(pcall(store.write, ROOT, { base = { kind = "working" }, reviewed = {}, comments = {} }), false)
    t.eq(store.read(ROOT), { kind = "saved", saved = SAVED })
  end)
end

test("a save that fails says why and leaves the save before", function (path)
  store.write(ROOT, SAVED)
  h.replace(vim.uv, "fs_write", function () return 3 end)
  local empty = { base = { kind = "working" }, reviewed = {}, comments = {} }
  t.eq({ store.write(ROOT, empty) }, { false, "the disk is full" })
  t.eq(store.read(ROOT), { kind = "saved", saved = SAVED })
  t.eq(beside(path), { "%some%repo.json" })
end)

test("a review can't be saved where a directory can't be made", function (path)
  put(vim.fs.dirname(path), "in the way")
  local saved, why = store.write(ROOT, SAVED)
  t.eq(saved, false)
  t.ok(h.must(why, "no reason") ~= "", "no reason")
end)

---@param message string
---@param lnum?   integer
---@return agent.review.Saved
local function saying(message, lnum)
  return {
    base = { kind = "working" },
    reviewed = {},
    message = message,
    comments = { { path = "a.lua", ft = "lua", text = "x", anchor = { kind = "lines", lnum = lnum or 1, code = { "x" } } } }
  }
end

test("what another Neovim saved meanwhile is moved aside, and mentioned", function (path)
  store.read(ROOT)
  t.eq({ store.write(ROOT, SAVED) }, { true })
  local theirs = with({ message = "theirs" })
  put(path, theirs)
  local mine = saying("mine")
  t.eq({ store.write(ROOT, mine) }, { true, kept(path) })
  t.eq(text_in(kept(path)), theirs)
  t.eq(store.read(ROOT), { kind = "saved", saved = mine })
  t.eq({ store.write(ROOT, mine) }, { true })
end)

test("what another Neovim saved meanwhile isn't deleted", function (path)
  store.write(ROOT, SAVED)
  local theirs = with({ message = "theirs" })
  put(path, theirs)
  t.eq({ store.clear(ROOT) }, { "others" })
  t.eq(text_in(path), theirs)
end)

--- The store of another Neovim.
---@return AgentReviewStore
local function another()
  return dofile(vim.api.nvim_get_runtime_file("lua/agent/review/store.lua", false)[1])
end

test("Neovims saving in turn keep the last save of each", function (path)
  local stores = { store, another(), another() }
  for turn = 1, 4 do
    for i, each in ipairs(stores) do t.eq(each.write(ROOT, saying(i .. " in turn " .. turn)), true) end
  end
  local kept_messages = {}
  for name in vim.fs.dir(vim.fs.dirname(path)) do
    local file = vim.fs.dirname(path) .. "/" .. name .. "/" .. vim.fs.basename(path)
    if vim.startswith(name, "kept") then table.insert(kept_messages, vim.json.decode(text_in(file)).message) end
  end
  table.sort(kept_messages)
  t.eq(kept_messages, { "1 in turn 4", "2 in turn 4", "3 in turn 3" })
  t.eq(store.read(ROOT), { kind = "saved", saved = saying("3 in turn 4") })
end)

test("a save that only says where the comments are now isn't another review", function (path)
  store.write(ROOT, saying("same", 1))
  local theirs = another()
  theirs.read(ROOT)
  t.eq({ theirs.write(ROOT, saying("same", 5)) }, { true })
  t.eq({ store.write(ROOT, saying("same", 9)) }, { true })
  t.eq(beside(path), { "%some%repo.json" })
  t.eq({ theirs.clear(ROOT) }, { "deleted" })
end)

test("a review another Neovim ended is saved again only with something new in it", function (path)
  store.write(ROOT, saying("mine"))
  another().read(ROOT)
  vim.fn.delete(path)
  t.eq({ store.write(ROOT, saying("mine", 7)) }, { true })
  t.eq(store.read(ROOT), { kind = "none" })
  store.write(ROOT, saying("mine"))
  vim.fn.delete(path)
  store.write(ROOT, saying("mine, and more"))
  t.eq(store.read(ROOT), { kind = "saved", saved = saying("mine, and more") })
end)

test("a review another Neovim changed is saved over only with something new in it", function (path)
  store.write(ROOT, saying("mine"))
  local theirs = another()
  theirs.read(ROOT)
  theirs.write(ROOT, saying("theirs"))
  t.eq({ store.write(ROOT, saying("mine", 7)) }, { true })
  t.eq(beside(path), { "%some%repo.json" })
  t.eq(store.read(ROOT), { kind = "saved", saved = saying("theirs") })
  theirs.write(ROOT, saying("theirs again"))
  t.eq({ store.write(ROOT, saying("mine, and more")) }, { true, h.must(vim.fn.glob(vim.fs.dirname(path) .. "/kept*/*", false, true)[1], "nothing is kept") })
  t.eq(store.read(ROOT), { kind = "saved", saved = saying("mine, and more") })
end)

test("the same review can be started again after it was cleared", function ()
  store.write(ROOT, SAVED)
  store.clear(ROOT)
  store.write(ROOT, SAVED)
  t.eq(store.read(ROOT), { kind = "saved", saved = SAVED })
end)

test("a save by a Neovim with a strange name is kept beside the others", function (path)
  local theirs = with({ by = "../../x" })
  put(path, theirs)
  t.eq({ store.write(ROOT, SAVED) }, { true, kept(path) })
  t.eq(text_in(kept(path)), theirs)
end)

for _, length in ipairs({ 241, 250 }) do
  test(("the review of a repo with a path of %d bytes is saved and kept"):format(length), function (path)
    local root = "/" .. ("d"):rep(length - 1)
    t.eq({ store.write(root, SAVED) }, { true })
    t.eq(store.read(root), { kind = "saved", saved = SAVED })
    local saved_at = vim.fs.dirname(path) .. "/" .. root:gsub("/", "%%") .. ".json"
    put(saved_at, "theirs")
    t.eq({ store.write(root, SAVED) }, { true })
    t.eq(text_in(kept(saved_at)), "theirs")
  end)
end

local COMMENT = { path = "a", ft = "", text = "x", anchor = { kind = "lines", lnum = 1, code = { "x" } } }

---@param fields table
---@return string
local function with_comment(fields)
  return with({ comments = { COMMENT, vim.tbl_extend("force", COMMENT, fields) } })
end

for _, case in ipairs({
  { with({ base = "HEAD" }), "base isn't a table" },
  { with({ base = { kind = "tag" } }), "base.kind isn't known" },
  { with({ base = { kind = "commit" } }), "base.sha isn't a string" },
  { with({ reviewed = { a = true } }), "reviewed isn't a list" },
  { with({ reviewed = { "a", vim.NIL } }), "reviewed[2] isn't a string" },
  { with({ reviewed = { "/a" } }), "reviewed[1] isn't a path in the repository" },
  { with({ message = 1 }), "message isn't a string" },
  { with_comment({ path = "a/../../b" }), "comments[2].path isn't a path in the repository" },
  { with_comment({ text = vim.NIL }), "comments[2].text isn't a string" },
  { with_comment({ encoding = 1 }), "comments[2].encoding isn't a string" },
  { with_comment({ anchor = { kind = "lines", lnum = 0, code = { "x" } } }), "comments[2].anchor.lnum isn't a line number" },
  { with_comment({ anchor = { kind = "lines", lnum = 1.5, code = { "x" } } }), "comments[2].anchor.lnum isn't a line number" },
  { with_comment({ anchor = { kind = "lines", lnum = 1, code = { 1 } } }), "comments[2].anchor.code[1] isn't a string" },
  { with_comment({ anchor = { kind = "lines", lnum = 1, code = { "x" }, around = { before = {} } } }), "comments[2].anchor.around.after isn't a table" },
  { "[]", "base isn't a table" },
  { with({}):sub(1, 40) },
  { "" }
}) do
  local text, why = case[1], case[2]
  test("not read, and moved aside by the next save: " .. (why or vim.inspect(text)), function (path)
    put(path, text)
    local found = store.read(ROOT)
    assert(found.kind == "unreadable", "it was read")
    t.eq(found.path, path)
    if why then t.eq(found.why, why) end
    t.eq(text_in(path), text)
    t.eq({ store.write(ROOT, SAVED) }, { true })
    t.eq(store.read(ROOT), { kind = "saved", saved = SAVED })
    t.eq(text_in(kept(path)), text)
  end)
end

test("each review that can't be read is kept", function (path)
  for _, text in ipairs({ "one", "two" }) do
    put(path, text)
    store.write(ROOT, SAVED)
  end
  t.eq(text_in(kept(path)), "one")
  t.eq(text_in(vim.fs.dirname(path) .. "/kept2/" .. vim.fs.basename(path)), "two")
end)

test("a review that can't be read or moved isn't written over", function (path)
  put(path, "mine")
  h.replace(vim.uv, "fs_rename", function () return nil, "EPERM: operation not permitted", "EPERM" end)
  t.eq({ store.write(ROOT, SAVED) }, { false, "EPERM: operation not permitted" })
  t.eq(text_in(path), "mine")
end)
