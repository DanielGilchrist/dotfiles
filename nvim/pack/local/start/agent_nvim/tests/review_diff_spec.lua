local t = require("t")
local h = require("helpers")
local repos = require("review_repo")
local unified = require("review_unified")
local diff = require("agent.review.diff")

---@param what string
---@param cond fun(): boolean
local function eventually(what, cond)
  t.ok(vim.wait(3000, cond, 5), what)
end

--- Runs `fn` in a repo whose `a.lua` changed on lines 5 and 8 since its only
--- commit, with that file open.
---@param what string
---@param fn   fun(repo: tests.Repo, buf: integer)
local function test(what, fn)
  t.test(what, function ()
    h.replace(vim.api, "nvim_echo", function () end)
    h.replace(vim.o, "swapfile", false)
    local repo = repos.new()
    repo:write("a.lua", "1\n2\n3\n4\n5\n6\n7\n8\n9\n")
    repo:commit("one")
    repo:write("a.lua", "1\n2\n3\n4\nfive\n6\n7\neight\n9\n")
    vim.cmd.edit(vim.fn.fnameescape(repo.root .. "/a.lua"))
    local ok, err = xpcall(fn, debug.traceback, repo, vim.api.nvim_get_current_buf())
    diff.close()
    if not ok then error(err, 0) end
  end)
end

---@param buf integer
local function shown(buf)
  eventually("no comparison in the buffer", function () return unified.marks(buf) > 0 end)
end

--- Waits longer than git takes to answer what it was asked.
local function settle()
  vim.wait(400)
end

test("the changes show and the cursor is on the first, without waiting for git", function (repo, buf)
  local waited = {}
  local system = vim.system
  h.replace(vim, "system", function (cmd, opts, on_exit)
    if not on_exit then waited[#waited + 1] = table.concat(cmd, " ") end
    return system(cmd, opts, on_exit)
  end)
  diff.open(repo.root, "HEAD")
  t.eq(unified.marks(buf), 0)
  shown(buf)
  t.eq(vim.api.nvim_win_get_cursor(0), { 5, 0 })
  diff.next_hunk()
  t.eq(vim.api.nvim_win_get_cursor(0), { 8, 0 })
  t.eq(waited, {})
end)

test("a cursor moved before git answers stays", function (repo, buf)
  diff.open(repo.root, "HEAD")
  h.cursor(2)
  shown(buf)
  t.eq(vim.api.nvim_win_get_cursor(0), { 2, 0 })
end)

test("a comparison closed before git answers shows nothing", function (repo, buf)
  diff.open(repo.root, "HEAD")
  diff.close()
  settle()
  t.eq(unified.marks(buf), 0)
  t.eq(vim.b[buf].unified_hunks, nil)
  t.eq(require("unified.state").is_active(), false)
end)

test("a comparison opened over another shows its own", function (repo, buf)
  local two = repo:commit("two")
  diff.open(repo.root, "HEAD~1")
  diff.open(repo.root, two)
  settle()
  t.eq(unified.marks(buf), 0)
  diff.open(repo.root, two)
  diff.open(repo.root, "HEAD~1")
  shown(buf)
end)

test("a buffer that is deleted and opened again shows the changes", function (repo, buf)
  diff.open(repo.root, "HEAD")
  shown(buf)
  vim.cmd("bdelete")
  vim.cmd.edit(vim.fn.fnameescape(repo.root .. "/a.lua"))
  t.eq(vim.api.nvim_get_current_buf(), buf)
  t.eq(unified.marks(buf), 0)
  diff.attach(buf)
  shown(buf)
end)

test("a buffer deleted before git answers is left alone", function (repo, buf)
  diff.open(repo.root, "HEAD")
  vim.cmd("bwipeout")
  settle()
  t.eq(vim.api.nvim_buf_is_valid(buf), false)
  t.eq(h.notified, {})
end)

test("the changes follow what is typed and what is compared with", function (repo, buf)
  diff.open(repo.root, "HEAD")
  shown(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "1", "2", "3", "4", "5", "6", "7", "8", "9" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf })
  eventually("the old changes stayed", function () return unified.marks(buf) == 0 end)
  diff.compare_with(repo:commit("two"))
  shown(buf)
end)

test("a file outside the repository isn't compared", function (repo, buf)
  diff.open(repo.root, "HEAD")
  shown(buf)
  local other = h.open("outside.txt", { "x" })
  diff.attach(other)
  settle()
  t.eq(unified.marks(other), 0)
end)
