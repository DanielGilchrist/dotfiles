local t = require("t")
local h = require("helpers")
local repos = require("review_repo")

local notes = vim.api.nvim_create_namespace("agent_review")

---@class tests.Review
---@field repo     tests.Repo
---@field review   AgentReview
---@field saved_at string Where a review is saved
---@field saved_at_before string Where one was before the format had a version
---@field pickers  table[]
---@field unified  string[] The arguments of each :Unified
---@field sent     string[]
---@field outcome  { value: agent.Outcome }
---@field choose   table<string, string> What to pick at a question, by its prompt's start
---@field asked    { prompt: string, options: string[] }[]
---@field preview? string[] The command the last picker preview ran

---@return tests.Repo repo with a commit of a ten line file
local function ten_lines()
  local repo = repos.new()
  local lines = {}
  for i = 1, 10 do lines[i] = "line " .. i end
  repo:write("src/a.lua", table.concat(lines, "\n") .. "\n")
  repo:commit("one")
  return repo
end

---@param what string
---@param cond fun(): boolean
local function eventually(what, cond)
  t.ok(vim.wait(3000, cond, 5), what .. "\nsaid: " .. vim.inspect(h.notified))
end

---@param a    tests.Review
---@param path string
local function open(a, path)
  vim.cmd.edit({ args = { a.repo.root .. "/" .. path }, magic = { file = false, bar = false } })
end

--- Reads the modules again, as a new Neovim would.
---@return AgentReview
local function load_review()
  package.loaded["agent.review.delivery"] = nil
  package.loaded["agent.review"] = nil
  return require("agent.review")
end

--- Runs `fn` in `make()`'s repo with a recipient that records what it is sent.
---@param what string
---@param make fun(): tests.Repo
---@param fn   fun(a: tests.Review)
local function test(what, make, fn)
  t.test(what, function ()
    local repo = make()
    local data = repo.root .. "-data"
    local sent, outcome = {}, { value = "sent" } ---@type string[], { value: agent.Outcome }
    h.replace(package.loaded, "agent.recipient", {
      for_review = function (_, on_found) on_found("fix") end,
      ---@async
      send = function (_, text)
        vim.async.await(1, vim.schedule)
        table.insert(sent, text)
        return outcome.value
      end
    })
    ---@type tests.Review
    local a = {
      repo = repo,
      review = load_review(),
      saved_at = data .. "/agent_review/v2/" .. repo.root:gsub("/", "%%") .. ".json",
      saved_at_before = data .. "/agent_review/" .. repo.root:gsub("/", "%%") .. ".json",
      pickers = {},
      unified = {},
      sent = sent,
      outcome = outcome,
      choose = {},
      asked = {}
    }
    h.replace(vim.fn, "stdpath", function () return data end)
    h.replace(vim.o, "swapfile", false)
    h.replace(Snacks, "picker", {
      pick = function (opts)
        table.insert(a.pickers, opts)
        return { closed = false, update_titles = function () end, refresh = function () end }
      end,
      preview = { cmd = function (cmd) a.preview = cmd end }
    })
    vim.api.nvim_create_user_command("Unified", function (opts) table.insert(a.unified, opts.args) end, { nargs = "*", force = true })
    h.replace(package.loaded, "unified.diff", { show = function () return false end })
    h.replace(vim.ui, "select", function (items, opts, on_choice)
      local options = vim.tbl_map(opts.format_item or tostring, items)
      table.insert(a.asked, { prompt = opts.prompt, options = options })
      for prompt, wanted in pairs(a.choose) do
        if vim.startswith(opts.prompt, prompt) then
          for i, option in ipairs(options) do
            if vim.startswith(option, wanted) then return on_choice(items[i]) end
          end
        end
      end
      on_choice(nil)
    end)
    local ok, err = xpcall(fn, debug.traceback, a)
    a.outcome.value = "sent"
    pcall(a.review.reset)
    if not ok then error(err, 0) end
  end)
end

---@param text string
local function answer(text)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
end

---@param a     tests.Review
---@param first integer
---@param last  integer
---@param text  string
local function comment(a, first, last, text)
  a.review.add_comment({ range = { first, last } })
  answer(text)
end

---@param a    tests.Review
---@param mode string
local function start(a, mode)
  a.choose["Review mode:"] = mode
  a.review.start()
  t.ok(a.review.status() ~= "", "no review started: " .. vim.inspect(h.notified))
end

---@param a    tests.Review
---@param kind string
---@return table picker the one opened last, from that source
local function picker(a, kind)
  eventually("no " .. kind .. " picker", function ()
    local last = a.pickers[#a.pickers]
    return last ~= nil and last.source == kind
  end)
  return a.pickers[#a.pickers]
end

---@param a tests.Review
---@return string[] each row of the changed files, as shown
local function changed(a)
  a.review.changed_files()
  local opts = picker(a, "agent_review_files")
  return vim.tbl_map(function (item)
    return table.concat(vim.tbl_map(function (chunk) return chunk[1] end, opts.format(item)))
  end, opts.finder())
end

---@return string[]
local function messages()
  return vim.tbl_map(function (note) return note.level .. ": " .. note.msg end, h.notified)
end

---@param message string
local function told(message)
  eventually("never said: " .. message, function () return vim.list_contains(messages(), message) end)
end

---@return integer[] rows of the comments marked in the current buffer, 1-based
local function marked()
  return vim.tbl_map(function (mark) return mark[2] + 1 end, h.extmarks(0, notes))
end

---@param a tests.Review
---@return string what the agent is told to read
local function read_by_agent(a)
  local path = h.must((a.sent[#a.sent] or ""):match("^Read `([^`]+)`"), "told to read nothing")
  return table.concat(vim.fn.readfile(path, "b"), "\n")
end

---@param a tests.Review
local function send(a)
  local before = #a.sent
  a.review.submit()
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
  eventually("nothing was sent", function () return #a.sent > before end)
  h.flush()
end

local MARKDOWN = [[
# Review comments

## Overview

look at
this

Notes on your recent changes. Please work through each one.

## 1. src/a.lua:2-3

```lua
line 2
line 3
```

rename
these

## 2. src/a.lua:5

```lua
line 5
```

why?

## 3. src/a.lua (whole file)

split it
]]

test("the agent reads the message, then each comment with its place and code", ten_lines, function (a)
  open(a, "src/a.lua")
  vim.bo.filetype = "lua"
  start(a, "Working tree")
  a.review.set_message()
  answer("look at\nthis")
  comment(a, 2, 3, "rename\nthese")
  comment(a, 5, 5, "why?")
  a.review.add_file_comment()
  answer("split it")
  send(a)
  t.eq(read_by_agent(a), MARKDOWN)
  told("info: sent 3 comment(s) to fix")
  t.eq(a.review.status(), "")
end)

test("a comment moves with the lines typed above it", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 2, 3, "rename")
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new", "newer" })
  t.eq(marked(), { 4 })
  send(a)
  t.ok(read_by_agent(a):find("## 1. src/a.lua:4-5\n", 1, true), read_by_agent(a))
end)

test("a comment can be edited and removed where it is", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 2, 3, "rename")
  h.cursor(3)
  a.review.edit_comment()
  answer("drop")
  a.review.list()
  t.eq(picker(a, "agent_review_comments").items[1].text, "src/a.lua:2-3  drop")
  h.cursor(4)
  a.review.remove_at_cursor()
  t.eq(messages()[#h.notified], "info: no comment under cursor")
  h.cursor(2)
  a.review.remove_at_cursor()
  t.eq(messages()[#h.notified], "info: comment removed (0 pending)")
  t.eq(marked(), {})
end)

---@return tests.Repo
local function on_a_branch()
  local repo = ten_lines()
  repo:git("checkout", "-q", "-b", "topic")
  repo:write("src/b.lua", "b\n")
  repo:commit("two")
  return repo
end

test("a branch is compared with where it left main, and trunk isn't offered that", on_a_branch, function (a)
  open(a, "src/a.lua")
  start(a, "Branch")
  local fork = a.repo:git("rev-parse", "main")
  t.eq(a.asked, {
    {
      prompt = "Review mode:",
      options = { "Branch (all commits since main)", "Working tree (uncommitted changes)", "Since a commit…" }
    }
  })
  t.eq(a.unified, { fork })
  told(("info: reviewing vs main (%s)"):format(fork:sub(1, 8)))
  t.eq(changed(a), { "  src/b.lua  +1 -0" })
  a.review.reset()
  a.repo:git("checkout", "-q", "main")
  a.review.start()
  t.eq(h.must(a.asked[2], "not asked").options, { "Working tree (uncommitted changes)", "Since a commit…" })
end)

test("a commit can be picked to compare with", on_a_branch, function (a)
  open(a, "src/a.lua")
  a.choose["Review mode:"] = "Since a commit"
  a.review.start()
  local opts = picker(a, "agent_review_commits")
  t.eq(#opts.items, 2)
  t.ok(opts.items[1].text:match("^%x+ two$"), opts.items[1].text)
  opts.confirm({ close = function () end }, opts.items[2])
  h.flush()
  t.ok(a.review.status() ~= "", "no review started")
  t.eq(changed(a), { "  src/b.lua  +1 -0" })
end)

test("a repo without commits can be reviewed", repos.new, function (a)
  a.repo:write("a.txt", "one\ntwo\n")
  open(a, "a.txt")
  start(a, "Working tree")
  t.eq(changed(a), { "  a.txt  +2 -0" })
end)

test("reviewed files sort last and are counted", on_a_branch, function (a)
  a.repo:write("new.txt", "one\ntwo")
  open(a, "src/b.lua")
  start(a, "Branch")
  t.eq(changed(a), { "  src/b.lua  +1 -0", "  new.txt  +2 -0" })
  t.eq(a.review.status(), "review 0/2")
  a.review.toggle_reviewed()
  t.eq(messages()[#h.notified], "info: ✓ marked src/b.lua (1/2 reviewed)")
  t.eq(changed(a), { "  new.txt  +2 -0", "✓ src/b.lua  +1 -0" })
  t.eq(a.review.status(), "review 1/2")
end)

test("ending a review with comments asks first", ten_lines, function (a)
  local answers = {}
  h.replace(vim.fn, "confirm", function (prompt, buttons)
    table.insert(answers, prompt)
    return h.index_of(vim.split((buttons:gsub("&", "")), "\n"), "Ok")
  end)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 1, 1, "x")
  a.review.start()
  t.eq(answers, { "Exit review? 1 pending comment(s) will be discarded." })
  t.eq(a.review.status(), "")
end)

--- The format reviews were saved in before it had a version.
---@param a      tests.Review
---@param fields table
local function saved_before(a, fields)
  vim.fn.mkdir(vim.fs.dirname(a.saved_at_before), "p")
  vim.fn.writefile({ vim.json.encode(vim.tbl_extend("keep", fields, { base = "HEAD", reviewed = {}, comments = {} })) }, a.saved_at_before)
end

local OLD_COMMENTS = {
  { relpath = "src/a.lua", ft = "lua", lnum = 2, nlines = 2, code = { "line 2", "line 3" }, text = "rename\nthese" },
  { relpath = "src/a.lua", ft = "lua", lnum = 5, nlines = 1, code = { "line 5" }, text = "why?" },
  { relpath = "src/a.lua", ft = "lua", lnum = 1, nlines = 1, code = {}, text = "split it", file_level = true }
}

test("a review saved by the version before resumes with everything in it", on_a_branch, function (a)
  saved_before(a, {
    base = a.repo:git("rev-parse", "main"),
    reviewed = { "src/b.lua" },
    comments = OLD_COMMENTS,
    message = "look at\nthis"
  })
  open(a, "src/a.lua")
  a.choose["Resume"] = "resume"
  a.review.start()
  t.eq(h.must(a.asked[1], "not asked").prompt, "Resume review? 3 comment(s), 1 file(s) marked")
  told("info: resumed review (3 comment(s))")
  t.eq(changed(a), { "✓ src/b.lua  +1 -0" })
  t.eq(marked(), { 1, 2, 5 })
  send(a)
  t.eq(read_by_agent(a), MARKDOWN)
end)

--- Opens the review of the file open now in a new Neovim, the last one having
--- been killed.
---@param a tests.Review
local function resume_after_kill(a)
  local path = vim.api.nvim_buf_get_name(0)
  a.review = load_review()
  vim.cmd("silent %bwipeout!")
  vim.cmd.edit(vim.fn.fnameescape(path))
  a.choose["Resume"] = "resume"
  a.review.start()
  t.ok(a.review.status() ~= "", "nothing to resume")
end

---@param a tests.Review
---@return string[] the comments, as listed
local function listed(a)
  a.review.list()
  return vim.tbl_map(function (item) return item.text end, picker(a, "agent_review_comments").items)
end

test("a killed Neovim loses nothing of a review", on_a_branch, function (a)
  open(a, "src/a.lua")
  start(a, "Branch")
  comment(a, 2, 3, "rename")
  resume_after_kill(a)
  t.eq(listed(a), { "src/a.lua:2-3  rename" })

  h.cursor(2)
  a.review.edit_comment()
  answer("drop")
  resume_after_kill(a)
  t.eq(listed(a), { "src/a.lua:2-3  drop" })

  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new" })
  vim.cmd("silent write")
  resume_after_kill(a)
  t.eq(listed(a), { "src/a.lua:3-4  drop" })

  a.review.set_message()
  answer("look")
  resume_after_kill(a)
  a.review.submit()
  t.ok(vim.list_contains(h.lines(0), "look"), "the message is gone")
  vim.cmd("close")

  a.review.toggle_reviewed()
  resume_after_kill(a)
  t.eq(changed(a), { "  src/b.lua  +1 -0", "✓ src/a.lua  +1 -0" })
  local opts = picker(a, "agent_review_files")
  opts.actions.agent_toggle_reviewed({ refresh = function () end, list = { move = function () end } }, opts.finder()[1])
  resume_after_kill(a)
  t.eq(changed(a), { "✓ src/a.lua  +1 -0", "✓ src/b.lua  +1 -0" })

  h.cursor(3)
  a.review.remove_at_cursor()
  resume_after_kill(a)
  t.eq(marked(), {})
end)

test("a saved comment is where it is in the file, whatever was typed and thrown away", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 2, 3, "rename")
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new" })
  t.eq(listed(a), { "src/a.lua:3-4  rename" })
  a.review.toggle_reviewed()
  vim.cmd("silent edit!")
  t.eq(listed(a), { "src/a.lua:2-3  rename" })
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new" })
  a.review.toggle_reviewed()
  resume_after_kill(a)
  t.eq(listed(a), { "src/a.lua:2-3  rename" })
end)

test("a review an older version saves meanwhile is mentioned when this one ends", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  saved_before(a, { comments = OLD_COMMENTS })
  a.review.reset()
  told("warn: a review of this repo saved by an older version is kept in\n" .. vim.fs.dirname(a.saved_at_before) .. "/kept/" .. vim.fs.basename(a.saved_at_before))
end)

test("a review that can't be saved says so", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  h.replace(vim.uv, "fs_rename", function () return nil, "ENOSPC: no space left on device", "ENOSPC" end)
  comment(a, 1, 1, "x")
  told("error: couldn't save the review: ENOSPC: no space left on device")
end)

test("a saved review that can't be read is reported and kept", ten_lines, function (a)
  local broken = vim.tbl_extend("force", h.must(OLD_COMMENTS[1], "no comment"), { lnum = "50" })
  saved_before(a, { comments = { broken, OLD_COMMENTS[2] } })
  local before = vim.fn.readfile(a.saved_at_before)
  open(a, "src/a.lua")
  a.review.start()
  t.eq(messages(), {
    "warn: the saved review can't be read: comments[1].lnum isn't a line number. A new one moves it to a directory beside it called kept:\n" .. a.saved_at_before
  })
  t.eq(vim.fn.readfile(a.saved_at_before), before)
  start(a, "Working tree")
  t.eq(vim.fn.readfile(vim.fs.dirname(a.saved_at_before) .. "/kept/" .. vim.fs.basename(a.saved_at_before)), before)
end)

test("a saved review outlives choosing to start fresh, until there is a new one", ten_lines, function (a)
  saved_before(a, { comments = OLD_COMMENTS })
  open(a, "src/a.lua")
  a.choose["Resume"] = "start fresh"
  a.review.start()
  a.choose["Resume"] = "resume"
  a.review.start()
  t.eq(#listed(a), 3)
end)

test("a review whose base is gone keeps its comments and asks for another", ten_lines, function (a)
  saved_before(a, { base = ("deadbeef"):rep(5), comments = OLD_COMMENTS, message = "look at\nthis" })
  open(a, "src/a.lua")
  a.choose["Resume"] = "resume"
  a.review.start()
  t.eq(a.review.status(), "")
  told("warn: can't compare with deadbeef any more, pick something else. 3 comment(s) are kept.\nfatal: Needed a single revision")
  a.choose["Review mode:"] = "Working tree"
  a.review.start()
  t.eq(a.unified, { "HEAD" })
  t.eq(#listed(a), 3)
  send(a)
  t.eq(read_by_agent(a), MARKDOWN)
end)

test("a branch that is rebased is compared with where it leaves main now", on_a_branch, function (a)
  local refreshed = {}
  h.replace(package.loaded, "unified.diff", { show = function () return true end })
  h.replace(package.loaded, "unified.state", { set_commit_base = function (rev) table.insert(refreshed, "base " .. rev) end })
  h.replace(package.loaded, "unified.utils.async", { run = function (fn) fn() end })
  h.replace(package.loaded, "unified.git", {
    show_git_diff_against_commit = function (rev) table.insert(refreshed, "diff " .. rev) end
  })
  open(a, "src/a.lua")
  start(a, "Branch")
  t.eq(changed(a), { "  src/b.lua  +1 -0" })
  a.repo:git("checkout", "-q", "main")
  a.repo:write("src/c.lua", "c\n")
  local main = a.repo:commit("three")
  a.repo:git("checkout", "-q", "topic")
  a.repo:git("rebase", "-q", "main")
  a.review.changed_files()
  eventually("not compared again", function () return #refreshed == 2 end)
  t.eq(refreshed, { "base " .. main, "diff " .. main })
  t.eq(changed(a), { "  src/b.lua  +1 -0" })
end)

test("a mark on a file that isn't changed isn't progress", on_a_branch, function (a)
  open(a, "src/a.lua")
  start(a, "Branch")
  changed(a)
  a.review.toggle_reviewed()
  t.eq(messages()[#h.notified], "info: ✓ marked src/a.lua (0/1 reviewed)")
  t.eq(a.review.status(), "review 0/1")
end)

test("ending a review with a message asks first", ten_lines, function (a)
  local asked = {}
  h.replace(vim.fn, "confirm", function (prompt)
    table.insert(asked, prompt)
    return 0
  end)
  open(a, "src/a.lua")
  start(a, "Working tree")
  a.review.set_message()
  answer("look")
  a.review.start()
  comment(a, 1, 1, "x")
  a.review.start()
  t.eq(asked, {
    "Exit review? The message will be discarded.",
    "Exit review? 1 pending comment(s) and the message will be discarded."
  })
  t.ok(a.review.status() ~= "", "the review ended")
end)

---@return string[] the pages of the preview, joined as they are sent
local function previewed()
  local title = h.must(vim.api.nvim_win_get_config(0).title, "no preview is open")
  local pages = {}
  for i = 1, h.must(tonumber(title[1][1]:match("/(%d+)")), "no page count") do
    pages[i] = table.concat(h.lines(0), "\n")
    vim.api.nvim_feedkeys("]", "xt", false)
  end
  return pages
end

test("the preview is the text that is sent", ten_lines, function (a)
  open(a, "src/a.lua")
  vim.bo.filetype = "lua"
  start(a, "Working tree")
  comment(a, 2, 3, "rename")
  comment(a, 5, 5, "why?")
  a.review.submit()
  local pages = previewed()
  t.eq(#pages, 2)
  vim.cmd("close")
  send(a)
  t.eq(read_by_agent(a), table.concat(pages, "\n"))
end)

test("a review that changes while it is previewed is shown again before it is sent", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 2, 3, "rename")
  local buf = vim.api.nvim_get_current_buf()
  a.review.submit()
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "new" })
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
  told("warn: the review changed while you looked at it. This is how it is now")
  t.eq(a.sent, {})
  t.ok(vim.list_contains(h.lines(0), "## 1. src/a.lua:3-4"), "not the new place")
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
  told("info: sent 1 comment(s) to fix")
end)

local ODD = "od d/\"q\" %#\t\\ü\n[a]*.txt"

test("a file with an awkward name is listed, opened, marked and commented on", ten_lines, function (a)
  a.repo:write(ODD, "one\n")
  open(a, "src/a.lua")
  start(a, "Working tree")
  t.eq(changed(a), { "  od d/\"q\" %#^I\\ü^@[a]*.txt  +1 -0" })
  local opts = picker(a, "agent_review_files")
  opts.confirm({ close = function () end }, opts.finder()[1])
  h.flush()
  t.eq(vim.api.nvim_buf_get_name(0), a.repo.root .. "/" .. ODD)
  t.eq(h.lines(0), { "one" })
  a.review.toggle_reviewed()
  t.eq(a.review.status(), "review 1/1")
  a.review.add_file_comment()
  answer("odd")
  t.eq(listed(a), { "od d/\"q\" %#^I\\ü^@[a]*.txt (whole file)  odd" })
  send(a)
  t.ok(read_by_agent(a):find("## 1. " .. ODD .. " (whole file)", 1, true), read_by_agent(a))
end)

test("a comment on lines that saving takes away is on those left", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  vim.api.nvim_buf_set_lines(0, -1, -1, false, { "", "" })
  vim.api.nvim_create_autocmd("BufWritePre", {
    buffer = 0,
    callback = function () vim.api.nvim_buf_set_lines(0, 10, -1, false, {}) end
  })
  comment(a, 9, 12, "x")
  t.eq(listed(a), { "src/a.lua:9-10  x" })
end)

test("saving an empty message clears it", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  a.review.set_message()
  answer("look")
  a.review.set_message()
  answer("")
  told("info: review message cleared")
  resume_after_kill(a)
  a.review.set_message()
  t.eq(h.lines(0), { "" })
end)
