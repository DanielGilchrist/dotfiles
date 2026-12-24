local t = require("t")
local h = require("helpers")
local repos = require("review_repo")
local unified = require("review_unified")
local file_utils = require("utils.file")

local notes = vim.api.nvim_create_namespace("agent_review")

---@class tests.Review
---@field repo     tests.Repo
---@field review   AgentReview
---@field saved_at string Where a review is saved
---@field saved_at_before string Where one was before the format had a version
---@field pickers  table[]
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
  package.loaded["agent.review.store"] = nil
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
    h.replace(vim.api, "nvim_echo", function () end)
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

---@param a tests.Review
local function started(a)
  eventually("no review started", function () return a.review.status() ~= "" end)
end

---@param a    tests.Review
---@param mode string
local function start(a, mode)
  a.choose["Review mode:"] = mode
  a.review.start()
  started(a)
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

--- Presses the key that starts a review, up to its `n`th question.
---@param a tests.Review
---@param n integer
local function start_asking(a, n)
  a.review.start()
  eventually("never asked", function () return #a.asked == n end)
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
  vim.cmd("silent write")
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
  t.eq(unified.base(), fork)
  told(("info: reviewing vs main (%s)"):format(fork:sub(1, 8)))
  t.eq(changed(a), { "  src/b.lua  +1 -0" })
  a.review.reset()
  a.repo:git("checkout", "-q", "main")
  a.choose = {}
  start_asking(a, 2)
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
  started(a)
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
  started(a)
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
  started(a)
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
  start_asking(a, 1)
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
  start_asking(a, 2)
  a.choose["Resume"] = "resume"
  a.review.start()
  started(a)
  t.eq(#listed(a), 3)
end)

test("a review whose base is gone keeps its comments and asks for another", ten_lines, function (a)
  saved_before(a, { base = ("deadbeef"):rep(5), comments = OLD_COMMENTS, message = "look at\nthis" })
  open(a, "src/a.lua")
  a.choose["Resume"] = "resume"
  start_asking(a, 2)
  t.eq(a.review.status(), "")
  told("warn: can't compare with deadbeef any more, pick something else. 3 comment(s) are kept.\nfatal: Needed a single revision")
  start(a, "Working tree")
  t.eq(unified.base(), "HEAD")
  t.eq(#listed(a), 3)
  send(a)
  t.eq(read_by_agent(a), MARKDOWN)
end)

test("a branch that is rebased is compared with where it leaves main now", on_a_branch, function (a)
  open(a, "src/a.lua")
  start(a, "Branch")
  t.eq(changed(a), { "  src/b.lua  +1 -0" })
  a.repo:git("checkout", "-q", "main")
  a.repo:write("src/a.lua", "line 0\n" .. table.concat(vim.fn.readfile(a.repo.root .. "/src/a.lua"), "\n") .. "\n")
  local main = a.repo:commit("three")
  a.repo:git("checkout", "-q", "topic")
  a.repo:git("rebase", "-q", "main")
  a.review.changed_files()
  eventually("not compared again", function () return unified.base() == main end)
  eventually("not shown again", function () return unified.marks(0) > 0 end)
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
  vim.api.nvim_buf_call(buf, function () vim.cmd("silent write") end)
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

local written = 0

--- What an agent does to a file while it is open.
---@param a     tests.Review
---@param lines string[]
local function rewrite(a, lines)
  a.repo:write("src/a.lua", table.concat(lines, "\n") .. "\n")
  written = written + 1
  local later = os.time() + 5 * written
  vim.uv.fs_utime(a.repo.root .. "/src/a.lua", later, later)
end

local function reload()
  h.replace(vim.o, "autoread", true)
  vim.cmd("silent checktime")
end

---@param a     tests.Review
---@param first integer
---@param last  integer
---@param new   string[]
---@return string[] lines of the file with those replaced
local function with(a, first, last, new)
  local lines = vim.fn.readfile(a.repo.root .. "/src/a.lua")
  local out = vim.list_slice(lines, 1, first - 1)
  vim.list_extend(out, new)
  return vim.list_extend(out, lines, last + 1)
end

---@param a tests.Review
---@return integer lnum of the first comment, as saved
local function saved_lnum(a)
  return vim.json.decode(table.concat(vim.fn.readfile(a.saved_at))).comments[1].anchor.lnum
end

---@return string the first line of the first comment shown in the current buffer
local function shown()
  local mark = h.must(h.extmarks(0, notes)[1], "no comment is shown")
  local line = h.must(h.must(mark[4].virt_lines, "no text is shown")[1], "no text is shown")
  return h.must(line[1], "no text is shown")[1]
end

test("a comment follows its code when an agent writes above it", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 8, "rename")
  rewrite(a, with(a, 1, 1, { "new", "newer", "newest" }))
  reload()
  t.eq(marked(), { 9 })
  t.eq(saved_lnum(a), 9)
  rewrite(a, with(a, 1, 5, {}))
  reload()
  t.eq(listed(a), { "src/a.lua:4-5  rename" })
  send(a)
  t.ok(read_by_agent(a):find("## 1. src/a.lua:4-5\n\n```\nline 7\nline 8\n```", 1, true), read_by_agent(a))
end)

test("a comment whose code an agent changes says so, to the agent too", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  rewrite(a, with(a, 1, 7, { "new", "line 1", "line 2", "line 3", "line 4", "line 5", "line 6", "changed" }))
  reload()
  t.eq(shown(), "  ▌ (outdated) rename")
  t.eq(listed(a), { "src/a.lua:8 (outdated)  rename" })
  h.cursor(8)
  a.review.edit_comment()
  answer("drop")
  a.review.submit()
  local page = h.must(previewed()[1], "no page")
  vim.cmd("close")
  t.ok(page:find("## 1. src/a.lua:8 (outdated)\n\nThis code has changed or is gone since the comment, so its line number is a guess. It was:\n\n```\nline 7\n```\n\ndrop", 1, true), page)
  rewrite(a, with(a, 8, 8, { "line 7" }))
  reload()
  t.eq(shown(), "  ▌ drop")
end)

test("a comment on a file that isn't open is sent where its code is", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  vim.cmd("bdelete")
  rewrite(a, with(a, 1, 1, { "new", "newer" }))
  t.eq(listed(a), { "src/a.lua:8  rename" })
  vim.fn.delete(a.repo.root .. "/src/a.lua")
  t.eq(listed(a), { "src/a.lua:8 (outdated)  rename" })
end)

test("a review resumes on code that moved meanwhile", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  rewrite(a, with(a, 1, 1, { "new", "newer" }))
  resume_after_kill(a)
  t.eq(marked(), { 8 })
  t.eq(saved_lnum(a), 8)
end)

---@return tests.Repo repo with twelve items that only differ by a name, of which there are three
local function repetitive()
  local repo = repos.new()
  local lines = {}
  for i = 1, 12 do vim.list_extend(lines, { "- name: item" .. i % 3, "  enabled: true", "  retries: 3", "  tags:", "    - a", "" }) end
  repo:write("src/a.lua", table.concat(lines, "\n") .. "\n")
  repo:commit("one")
  return repo
end

test("a comment whose block an agent deletes isn't moved to the next one", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 27, 27, "too few")
  local before = vim.fn.readfile(a.saved_at)
  local lines = vim.fn.readfile(a.repo.root .. "/src/a.lua")
  rewrite(a, with(a, 25, 30, {}))
  reload()
  t.eq(shown(), "  ▌ (outdated) too few")
  a.review.toggle_reviewed()
  a.review.toggle_reviewed()
  t.eq(vim.fn.readfile(a.saved_at), before)
  rewrite(a, lines)
  reload()
  t.eq(listed(a), { "src/a.lua:27  too few" })
end)

test("a comment is where it was after another branch was checked out for a while", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 27, 27, "too few")
  local lines = vim.fn.readfile(a.repo.root .. "/src/a.lua")
  rewrite(a, { "# rewritten", "- name: only", "  retries: 3", "" })
  reload()
  t.eq(listed(a), { "src/a.lua:3 (outdated)  too few" })
  rewrite(a, lines)
  reload()
  t.eq(listed(a), { "src/a.lua:27  too few" })
end)

test("a comment is where it was in unsaved lines after they were deleted for a while", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 9, 9, "too few")
  local function changed_text() vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 }) end
  vim.api.nvim_buf_set_lines(0, 0, 0, false, vim.api.nvim_buf_get_lines(0, 0, 18, false))
  changed_text()
  t.eq(marked(), { 27 })
  vim.cmd("let &undolevels = &undolevels")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, {})
  changed_text()
  t.eq(shown(), "  ▌ (outdated) too few")
  vim.cmd("silent undo")
  changed_text()
  t.eq(shown(), "  ▌ too few")
  t.eq(marked(), { 27 })
end)

test("a comment is where it is in the file after its buffer is wiped out unsaved", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 9, 9, "too few")
  vim.api.nvim_buf_set_lines(0, 0, 0, false, vim.api.nvim_buf_get_lines(0, 0, 18, false))
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
  t.eq(marked(), { 27 })
  vim.cmd("silent bwipeout!")
  open(a, "src/a.lua")
  t.eq(marked(), { 9 })
end)

test("a guess is still a guess after the next change", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 27, 27, "too few")
  vim.api.nvim_buf_set_lines(0, 18, 30, false, {})
  for _ = 1, 3 do
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
    t.eq(shown(), "  ▌ (outdated) too few")
  end
end)

local TWINS = {
  "function M.first(list)",
  "  local size = #list",
  "  if size == 0 then",
  "    return nil",
  "  end",
  "  return list[1]",
  "end",
  "",
  "function M.find(list, wanted)",
  "  local found = list[wanted]",
  "  if not found then",
  "    return nil",
  "  end",
  "  return found.value",
  "end"
}

---@return tests.Repo repo with two functions that both return nil
local function twins()
  local repo = repos.new()
  repo:write("src/a.lua", table.concat(TWINS, "\n") .. "\n")
  repo:commit("one")
  return repo
end

test("a comment on a line with an equal one follows it when an agent writes above and beside it", twins, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 12, 12, "raise")
  rewrite(a, with(a, 12, 11, { "    log(wanted)", "    count()" }))
  reload()
  t.eq({ shown(), marked() }, { "  ▌ raise", { 14 } })
  vim.cmd("bdelete")
  rewrite(a, with(a, 1, 0, { "local M = {}", "" }))
  t.eq(listed(a), { "src/a.lua:16  raise" })
  rewrite(a, with(a, 16, 15, { "    more()" }))
  t.eq(listed(a), { "src/a.lua:17  raise" })
end)

test("a comment on a line with an equal one follows it through one change after another", twins, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 12, 12, "raise")
  rewrite(a, with(a, 11, 11, { "  if found == nil then" }))
  reload()
  rewrite(a, with(a, 13, 15, { "  else", "    return found.value", "  end", "end" }))
  reload()
  t.eq({ shown(), marked() }, { "  ▌ raise", { 12 } })
end)

test("a comment on a line with an equal one follows it while lines are typed beside it", twins, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 12, 12, "raise")
  for lnum = 13, 15 do
    vim.api.nvim_buf_set_lines(0, 11, 11, false, { "    log(wanted)" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
    t.eq({ shown(), marked() }, { "  ▌ raise", { lnum } })
  end
end)

test("a comment whose code is changed and moved is found again where it would be", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 1, 1, "why?")
  comment(a, 27, 27, "too few")
  rewrite(a, with(a, 27, 27, { "  retries: 5" }))
  reload()
  t.eq(listed(a), { "src/a.lua:1  why?", "src/a.lua:27 (outdated)  too few" })
  rewrite(a, with(a, 7, 6, { "# one", "# two" }))
  reload()
  rewrite(a, with(a, 29, 29, { "  retries: 3" }))
  reload()
  t.eq(listed(a), { "src/a.lua:1  why?", "src/a.lua:29  too few" })
end)

test("a comment isn't on the only copy left of code that was deleted", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "drop this")
  rewrite(a, { "x", "line 7", "y", "line 7", "z" })
  reload()
  t.eq(vim.json.decode(table.concat(vim.fn.readfile(a.saved_at))).comments[1].anchor.around.alone, nil)
  rewrite(a, { "x", "line 7", "y", "z" })
  reload()
  t.eq(shown(), "  ▌ (outdated) drop this")
end)

test("the sign is where the list says when every line was replaced", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 27, 27, "too few")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.list_extend({ "# new" }, h.lines(0)))
  t.eq(listed(a), { "src/a.lua:28  too few" })
  t.eq({ shown(), marked() }, { "  ▌ too few", { 28 } })
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "x", "  retries: 3" })
  t.eq(listed(a), { "src/a.lua:2 (outdated)  too few" })
  t.eq({ shown(), marked() }, { "  ▌ (outdated) too few", { 2 } })
end)

test("lines that only move with what was typed aren't saved as moved", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new" })
  vim.cmd("hide enew")
  open(a, "src/a.lua")
  a.review.toggle_reviewed()
  t.eq(marked(), { 8 })
  t.eq(saved_lnum(a), 7)
end)

test("what a comment is recognised by stays as it was when only its code is", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  local lines = vim.fn.readfile(a.repo.root .. "/src/a.lua")
  local before = vim.json.decode(table.concat(vim.fn.readfile(a.saved_at))).comments[1].anchor.around
  rewrite(a, { "x", "line 7", "y" })
  reload()
  t.eq(marked(), { 2 })
  t.eq(vim.json.decode(table.concat(vim.fn.readfile(a.saved_at))).comments[1].anchor.around, before)
  rewrite(a, lines)
  reload()
  t.eq(marked(), { 7 })
end)

test("a file with many comments is read once at a time", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  for i = 1, 5 do comment(a, i, i, "x") end
  local reads = 0
  local get_lines, read = vim.api.nvim_buf_get_lines, file_utils.read
  h.replace(vim.api, "nvim_buf_get_lines", function (...)
    reads = reads + 1
    return get_lines(...)
  end)
  h.replace(file_utils, "read", function (path)
    reads = reads + 1
    return read(path)
  end)
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
  t.eq(reads, 1)
  a.review.list()
  t.eq(reads, 2)
  vim.cmd("bdelete")
  reads = 0
  a.review.list()
  t.eq(reads, 1)
end)

test("undoing a reload and saving keeps a comment on its code", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  rewrite(a, with(a, 1, 1, { "new", "newer", "newest" }))
  vim.cmd("silent edit!")
  t.eq(marked(), { 9 })
  vim.cmd("silent undo")
  vim.cmd("silent write!")
  t.eq(marked(), { 7 })
  t.eq(saved_lnum(a), 7)
end)

test("a formatter that replaces every line keeps a comment on its code", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  vim.api.nvim_create_autocmd("BufWritePre", {
    buffer = 0,
    once = true,
    callback = function ()
      local lines = vim.tbl_map(function (line) return "  " .. line end, h.lines(0))
      vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.list_extend({ "do" }, lines))
    end
  })
  vim.cmd("silent write")
  t.eq(marked(), { 8 })
  t.eq(saved_lnum(a), 8)
end)

test("a buffer saved under another name leaves its comments to the file", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  vim.cmd("silent file " .. vim.fn.fnameescape(a.repo.root .. "/src/other.lua"))
  t.eq(marked(), {})
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new" })
  vim.cmd("silent write")
  t.eq(marked(), {})
  t.eq(listed(a), { "src/a.lua:7  rename" })
  open(a, "src/a.lua")
  t.eq(marked(), { 7 })
end)

test("a file saved as another is written, and leaves its comments to the first", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new" })
  vim.cmd("silent saveas " .. vim.fn.fnameescape(a.repo.root .. "/src/other.lua"))
  t.eq(#vim.fn.readfile(a.repo.root .. "/src/other.lua"), 11)
  t.eq({ marked(), listed(a), saved_lnum(a) }, { {}, { "src/a.lua:7  rename" }, 7 })
  open(a, "src/a.lua")
  t.eq(marked(), { 7 })
end)

test("a file saved as another with comments shows those, in what is there now", ten_lines, function (a)
  a.repo:write("src/b.lua", "one\ntwo\nline 9\n")
  open(a, "src/b.lua")
  start(a, "Working tree")
  comment(a, 3, 3, "keep")
  vim.cmd("bdelete")
  open(a, "src/a.lua")
  comment(a, 7, 7, "rename")
  vim.cmd("silent saveas! " .. vim.fn.fnameescape(a.repo.root .. "/src/b.lua"))
  t.eq(#vim.fn.readfile(a.repo.root .. "/src/b.lua"), 10)
  t.eq({ marked(), listed(a) }, { { 9 }, { "src/b.lua:9  keep", "src/a.lua:7  rename" } })
  open(a, "src/a.lua")
  t.eq(marked(), { 7 })
end)

test("a comment is outdated while its code is edited away", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 5, 7, "rename")
  vim.cmd("6delete")
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
  t.eq(shown(), "  ▌ (outdated) rename")
  t.eq(listed(a), { "src/a.lua:5-6 (outdated)  rename" })
  vim.cmd("silent undo")
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
  t.eq(shown(), "  ▌ rename")
  t.eq(listed(a), { "src/a.lua:5-7  rename" })
end)

test("starting a review never waits for git", on_a_branch, function (a)
  open(a, "src/b.lua")
  local waited = {}
  local system = vim.system
  h.replace(vim, "system", function (cmd, opts, on_exit)
    if not on_exit then waited[#waited + 1] = table.concat(cmd, " ") end
    return system(cmd, opts, on_exit)
  end)
  start(a, "Branch")
  eventually("no changes shown", function () return unified.marks(0) > 0 end)
  t.eq(waited, {})
end)

test("starting a review twice asks once and starts one", ten_lines, function (a)
  open(a, "src/a.lua")
  a.choose["Review mode:"] = "Working tree"
  a.review.start()
  a.review.start()
  started(a)
  vim.wait(200)
  t.eq(#a.asked, 1)
  t.eq(messages(), { "info: reviewing vs working tree (HEAD)" })
end)

test("a question left open is dropped when a review is started anew", ten_lines, function (a)
  open(a, "src/a.lua")
  local select = vim.ui.select
  ---@type fun()?
  local answer_late
  h.replace(vim.ui, "select", function (items, opts, on_choice)
    table.insert(a.asked, { prompt = opts.prompt, options = {} })
    answer_late = function () on_choice(items[1]) end
  end)
  start_asking(a, 1)
  h.replace(vim.ui, "select", select)
  start(a, "Working tree")
  comment(a, 1, 1, "x")
  h.must(answer_late, "never asked")()
  vim.wait(200)
  t.eq(listed(a), { "src/a.lua:1  x" })
end)

test("a review starts from a picker that never says it closed", ten_lines, function (a)
  local select = vim.ui.select
  h.replace(vim.ui, "select", function (items, opts, on_choice)
    vim.schedule(function () select(items, opts, on_choice) end)
    return { close = function () end, is_closing = function () return false end }
  end)
  open(a, "src/a.lua")
  start(a, "Working tree")
end)

test("a user who moved on before git answered isn't asked anything", ten_lines, function (a)
  open(a, "src/a.lua")
  a.review.start()
  vim.cmd("split")
  told("info: didn't open the review, since you moved on. <leader>arr asks again")
  t.eq(a.asked, {})
  t.eq(a.review.status(), "")
end)

--- Calls `fn` when git is asked for the revision to compare with.
---@param fn fun()
local function on_resolve(fn)
  local system = vim.system
  h.replace(vim, "system", function (cmd, opts, on_exit)
    if vim.list_contains(cmd, "--revs-only") then fn() end
    return system(cmd, opts, on_exit)
  end)
end

test("a user who moved on after the last question gets no review", ten_lines, function (a)
  open(a, "src/a.lua")
  a.choose["Review mode:"] = "Working tree"
  on_resolve(function () vim.cmd("split") end)
  a.review.start()
  told("info: didn't open the review, since you moved on. <leader>arr asks again")
  vim.wait(100)
  t.eq(a.review.status(), "")
end)

test("a review is reset before git answered", ten_lines, function (a)
  open(a, "src/a.lua")
  a.choose["Review mode:"] = "Working tree"
  on_resolve(function () vim.schedule(a.review.reset) end)
  a.review.start()
  told("info: review not started")
  vim.wait(200)
  t.eq(a.review.status(), "")
  a.review.reset()
  t.eq(messages()[#h.notified], "warn: no active review (start one with <leader>arr)")
end)

test("starting a review asks git once what to compare with", ten_lines, function (a)
  local asked = 0
  on_resolve(function () asked = asked + 1 end)
  open(a, "src/a.lua")
  start(a, "Working tree")
  eventually("the changes were never listed", function () return a.review.status() == "review 0/0" end)
  t.eq(asked, 1)
end)

test("a buffer without a file is reviewed in the current directory", ten_lines, function (a)
  local before = vim.fn.getcwd()
  vim.cmd("enew")
  vim.cmd.cd(vim.fn.fnameescape(a.repo.root .. "/src"))
  start(a, "Working tree")
  vim.cmd.cd(vim.fn.fnameescape(before))
  a.repo:write("new.txt", "x\n")
  t.eq(changed(a), { "  new.txt  +1 -0" })
end)

local function quit()
  vim.api.nvim_exec_autocmds("VimLeavePre", {})
end

test("a review another Neovim ends isn't brought back by this one", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  vim.fn.delete(a.saved_at)
  quit()
  t.eq(vim.fn.filereadable(a.saved_at), 0)
  rewrite(a, with(a, 1, 1, { "new", "newer" }))
  reload()
  t.eq(marked(), { 8 })
  t.eq(vim.fn.filereadable(a.saved_at), 0)
  comment(a, 1, 1, "why?")
  quit()
  resume_after_kill(a)
  t.eq(listed(a), { "src/a.lua:8  rename", "src/a.lua:1  why?" })
end)

test("quitting with nothing new leaves what another Neovim saved", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  local theirs = vim.json.encode({ base = { kind = "working" }, reviewed = {}, comments = {}, message = "theirs" })
  vim.fn.writefile({ theirs }, a.saved_at)
  quit()
  t.eq(vim.fn.readfile(a.saved_at), { theirs })
  t.eq(vim.fn.isdirectory(vim.fs.dirname(a.saved_at) .. "/kept"), 0)
end)

test("ending a review leaves the one another Neovim saved", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  local theirs = vim.json.encode({ base = { kind = "working" }, reviewed = {}, comments = {}, message = "theirs" })
  vim.fn.writefile({ theirs }, a.saved_at)
  a.review.reset()
  told("warn: another Neovim saved its own review of this repo, that one is still there")
  t.eq(vim.fn.readfile(a.saved_at), { theirs })
end)

test("saving over what another Neovim saved keeps that too", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  local theirs = vim.json.encode({ base = { kind = "working" }, reviewed = {}, comments = {}, message = "theirs" })
  vim.fn.writefile({ theirs }, a.saved_at)
  comment(a, 7, 7, "rename")
  local kept = vim.fs.dirname(a.saved_at) .. "/kept/" .. vim.fs.basename(a.saved_at)
  told("warn: another Neovim reviews this repo too. What it saved is kept in\n" .. kept)
  t.eq(vim.fn.readfile(kept), { theirs })
end)

test("quitting saves a review whose file became unreadable", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 7, 7, "rename")
  vim.fn.writefile({ "garbage{" }, a.saved_at)
  quit()
  resume_after_kill(a)
  t.eq(listed(a), { "src/a.lua:7  rename" })
end)

test("a new comment stays on its line among identical blocks while another is outdated", function ()
  local repo = repos.new()
  local lines = { "version: 1", "" }
  for _ = 1, 8 do vim.list_extend(lines, { "- case", "  input", "  expect", "    ok", "    rows", "" }) end
  repo:write("src/a.lua", table.concat(lines, "\n") .. "\n")
  repo:commit("one")
  return repo
end, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 1, 1, "why?")
  local lines = with(a, 1, 1, { "version: 2", "", "- case", "  input", "  expect", "    ok", "    rows" })
  rewrite(a, lines)
  reload()
  comment(a, 19, 19, "rows")
  t.eq(listed(a), { "src/a.lua:1 (outdated)  why?", "src/a.lua:19  rows" })
end)

---@param a tests.Review
---@return string[] where the agent is told each comment is
local function headings(a)
  a.review.submit()
  local out = {}
  for _, page in ipairs(previewed()) do table.insert(out, page:match("## %d+%. ([^\n]+)")) end
  vim.cmd("close")
  return out
end

test("an agent is told where comments are in the file, not in unsaved changes", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 2, 2, "above")
  comment(a, 5, 5, "on")
  comment(a, 8, 9, "below")
  vim.api.nvim_buf_set_lines(0, 4, 5, false, { "changed", "line 5.5", "line 5.6" })
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "new" })
  t.eq(listed(a), { "src/a.lua:3  above", "src/a.lua:6-8 (outdated)  on", "src/a.lua:11-12  below" })
  t.eq(headings(a), { "src/a.lua:2", "src/a.lua:5", "src/a.lua:8-9" })
  t.eq(marked(), { 3, 6, 11 })
  send(a)
  t.ok(read_by_agent(a):find("## 2. src/a.lua:5\n\n```\nline 5\n```\n\non", 1, true), read_by_agent(a))
end)

test("an agent is told what it changed in the file while there are unsaved changes", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 5, 5, "mid")
  comment(a, 9, 9, "low")
  vim.api.nvim_buf_set_lines(0, 4, 5, false, { "typed" })
  rewrite(a, with(a, 1, 1, { "new", "newer" }))
  rewrite(a, with(a, 6, 6, { "changed" }))
  t.eq(headings(a), { "src/a.lua:6 (outdated)", "src/a.lua:10" })
end)

test("an agent is told what it changed in a file that wasn't read again", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 5, 5, "mid")
  rewrite(a, with(a, 5, 5, { "new", "changed" }))
  t.eq(headings(a), { "src/a.lua:5-6 (outdated)" })
end)

test("a comment in a file that isn't there yet says so", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  open(a, "missing/b.lua")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "two", "three" })
  comment(a, 2, 2, "why?")
  t.eq(headings(a), { "missing/b.lua:2 (unsaved)" })
  vim.cmd("silent write ++p")
  t.eq(headings(a), { "missing/b.lua:2" })
end)

for _, case in ipairs({
  { "new lines", 4, 4, { "typed", "typed too" }, 5, 6, "src/a.lua:5 (unsaved)" },
  { "a changed line", 4, 5, { "typed" }, 5, 5, "src/a.lua:5 (unsaved)" },
  { "lines below new ones", 0, 0, { "typed", "typed too" }, 8, 8, "src/a.lua:6" }
}) do
  local what, from, to, lines, first, last, heading = unpack(case)
  test("a comment on " .. what .. " in a file that can't be saved says where that is", ten_lines, function (a)
    open(a, "src/a.lua")
    start(a, "Working tree")
    vim.bo.readonly = true
    vim.api.nvim_buf_set_lines(0, from, to, false, lines)
    local code = vim.api.nvim_buf_get_lines(0, first - 1, last, false)
    comment(a, first, last, "why?")
    t.ok(vim.bo.modified, "it was saved")
    t.eq({ shown(), marked() }, { "  ▌ why?", { first } })
    t.eq(headings(a), { heading })
    send(a)
    t.ok(read_by_agent(a):find("\n" .. table.concat(code, "\n") .. "\n```\n\nwhy?", 1, true), read_by_agent(a))
    t.eq(read_by_agent(a):find("This code is in unsaved changes", 1, true) ~= nil, heading:find("unsaved") ~= nil)
  end)
end

test("a comment on unsaved lines is on them in the file once they are saved", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  vim.bo.readonly = true
  vim.api.nvim_buf_set_lines(0, 4, 4, false, { "typed" })
  comment(a, 5, 5, "why?")
  vim.cmd("silent write!")
  t.eq(headings(a), { "src/a.lua:5" })
  t.eq(saved_lnum(a), 5)
end)

test("a comment on a line with equal ones is on its own in a file that can't be saved", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  vim.bo.readonly = true
  local typed = {}
  for i = 1, 12 do typed[i] = "typed " .. i end
  vim.api.nvim_buf_set_lines(0, 0, 0, false, typed)
  comment(a, 39, 39, "too few")
  t.eq(headings(a), { "src/a.lua:27" })
  t.eq(saved_lnum(a), 27)
end)

test("a file in another encoding is read as its buffer is", repos.new, function (a)
  a.repo:write("src/a.lua", "one\ncaf\233\nthree\n")
  a.repo:commit("one")
  open(a, "src/a.lua")
  t.eq(vim.bo.fileencoding, "latin1")
  start(a, "Working tree")
  comment(a, 2, 2, "accent")
  t.eq(headings(a), { "src/a.lua:2" })
end)

---@param n integer
---@return string[]
local function new_lines(n)
  local out = {}
  for i = 1, n do out[i] = "new " .. i end
  return out
end

test("a comment is on its code when lines are added above that while it is written", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  local buf = vim.api.nvim_get_current_buf()
  a.review.add_comment({ range = { 27, 27 } })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, new_lines(18))
  answer("too few")
  t.eq({ marked(), listed(a) }, { { 45 }, { "src/a.lua:45  too few" } })
end)

---@return tests.Repo repo with forty items that are all the same
local function identical()
  local repo = repos.new()
  repo:write("src/a.lua", ("- name: x\n  retries: 3\n  tags: []\n"):rep(40))
  repo:commit("one")
  return repo
end

test("a comment on one of many identical items stays on it when another is typed above while it is written", identical, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  local buf = vim.api.nvim_get_current_buf()
  a.review.add_comment({ range = { 41, 41 } })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "- name: x", "  retries: 3", "  tags: []" })
  answer("too few")
  t.eq({ marked(), listed(a) }, { { 44 }, { "src/a.lua:44  too few" } })
end)

test("a comment is on its code when an agent writes above that while it is written", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  a.review.add_comment({ range = { 27, 27 } })
  rewrite(a, with(a, 1, 0, new_lines(18)))
  reload()
  answer("too few")
  t.eq({ marked(), saved_lnum(a) }, { { 45 }, 45 })
end)

test("a comment is on its code in the file when that is saved while it is written", repetitive, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 3, 3, "first")
  local buf = vim.api.nvim_get_current_buf()
  a.review.add_comment({ range = { 27, 27 } })
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, new_lines(18))
  vim.api.nvim_buf_call(buf, function () vim.cmd("silent write") end)
  vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "typed" })
  answer("too few")
  t.eq(marked(), { 22, 46 })
  t.eq(headings(a), { "src/a.lua:21", "src/a.lua:45" })
end)

test("a comment that isn't written after all leaves nothing in the buffer", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  local function marks() return #vim.api.nvim_buf_get_extmarks(0, -1, 0, -1, {}) end
  local before = marks()
  a.review.add_comment({ range = { 2, 3 } })
  vim.api.nvim_feedkeys("q", "xt", false)
  eventually("marks are left", function () return marks() == before end)
end)

test("a comment is still shown once its prompt is gone", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 2, 3, "rename")
  local later = false
  vim.schedule(function () later = true end)
  eventually("nothing scheduled ran", function () return later end)
  t.eq(marked(), { 2 })
end)

test("a comment among identical items stays on its own when an agent writes above unsaved changes", identical, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  comment(a, 89, 89, "one")
  vim.bo.readonly = true
  vim.api.nvim_buf_set_lines(0, 0, 0, false, new_lines(12))
  rewrite(a, with(a, 1, 0, new_lines(9)))
  comment(a, 41, 41, "other")
  t.eq(headings(a), { "src/a.lua:98", "src/a.lua:38" })
end)

for _, case in ipairs({
  { "latin1", "one\ncaf\233\nthree\n" },
  { "utf-8", "\239\187\191one\ncaf\195\169\nthree\n" },
  { "utf-16le", "\255\254" .. h.must(vim.iconv("one\ncaf\195\169\nthree\n", "utf-8", "utf-16le"), "not converted") }
}) do
  local encoding, bytes = case[1], case[2]
  test("a file in " .. encoding .. " is read as such once its buffer is closed, and after a resume", ten_lines, function (a)
    open(a, "src/a.lua")
    start(a, "Working tree")
    a.repo:write("src/b.lua", bytes)
    open(a, "src/b.lua")
    t.eq(vim.bo.fileencoding, encoding)
    comment(a, 1, 2, "accent")
    vim.cmd("bdelete")
    t.eq({ listed(a), headings(a) }, { { "src/b.lua:1-2  accent" }, { "src/b.lua:1-2" } })
    resume_after_kill(a)
    t.eq({ listed(a), headings(a) }, { { "src/b.lua:1-2  accent" }, { "src/b.lua:1-2" } })
  end)
end

test("a comment on a file in another encoding is on its code while there are unsaved changes", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  a.repo:write("src/b.lua", "one\ncaf\233\nthree\n")
  open(a, "src/b.lua")
  vim.bo.readonly = true
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "typed" })
  comment(a, 3, 3, "accent")
  t.eq(headings(a), { "src/b.lua:2" })
end)

test("a file saved in another encoding since the comment is read as it is", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  a.repo:write("src/b.lua", "one\ncaf\233\nthree\n")
  open(a, "src/b.lua")
  comment(a, 2, 2, "accent")
  vim.bo.fileencoding = "utf-8"
  t.eq(headings(a), { "src/b.lua:2" })
  vim.cmd("silent write | bdelete")
  t.eq(headings(a), { "src/b.lua:2" })
end)

test("a comment made while a reply is being written doesn't save half of it", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  local path = a.repo.root .. "/src/a.lua"
  local before = vim.fn.readfile(path)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nfirst\nsecond\n", 9)
  t.eq(vim.bo.modified, true)
  comment(a, 7, 7, "rename")
  t.eq({ vim.fn.readfile(path), listed(a) }, { before, { "src/a.lua:7  rename" } })
end)

test("a comment doesn't save changes that aren't accepted yet", ten_lines, function (a)
  open(a, "src/a.lua")
  start(a, "Working tree")
  local path = a.repo.root .. "/src/a.lua"
  local before = vim.fn.readfile(path)
  h.run("generate", "x", "@@ replace lines 2-2 # one\nfirst\nsecond\n")
  comment(a, 7, 7, "rename")
  t.eq({ vim.fn.readfile(path), vim.bo.modified, headings(a) }, { before, true, { "src/a.lua:6" } })
  require("agent.generate.hunks").accept_all()
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "typed" })
  comment(a, 9, 9, "why?")
  t.eq({ vim.fn.readfile(path)[1], vim.bo.modified }, { "typed", false })
end)
