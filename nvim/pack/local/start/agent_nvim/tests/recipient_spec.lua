local t = require("t")
local h = require("helpers")
local at = require("attached")
local fake_agent = require("fake_agent")
local host = require("agent.host")
require("review_unified")

local DELIVERY = "prompt fix -- Read*"
local REFUSED = "error: couldn't send to fix: " .. vim.trim(h.must(fake_agent.REFUSED.err, "no error"))
local KEPT = "info: the prompt you were writing isn't sent, and :wqa won't quit while it's there. <leader>ap opens it, then <C-s> sends or q discards it"
local DAY_S = 24 * 60 * 60

---@return table<string, tests.agent.Answer>
local function elsewhere()
  return at.running({ fix = at.directory("wt/fix"), other = at.directory("wt/other") })
end

---@param keys string
local function press(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

---@param text string
local function write(text)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { text })
end

---@return string
local function text()
  return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
end

---@param a tests.Attached
---@return string
local function last_call(a)
  return h.must(fake_agent.lines(a.cli)[#a.cli.calls], "the CLI was never asked")
end

at.test("the composer names the tab's agent and sends to it", elsewhere, function (a)
  at.attach(a, "other")
  at.attach(a, "fix")
  a.cli.answers["prompt fix -- hi"] = {}
  require("agent.composer").show()
  t.eq(vim.wo.winbar, " prompt to fix: <C-s>/:wq submit, q/<C-c> cancel ")
  write("hi")
  press("<C-s>")
  at.eventually("the composer stayed", function () return vim.bo.buftype ~= "acwrite" end)
  t.eq(last_call(a), "prompt fix -- hi")
end)

for _, keys in ipairs({ "q", "<Esc><Esc>", "<C-c>", "i<C-c>" }) do
  at.test(keys .. " cancels the composer and drops its text", elsewhere, function (a)
    at.attach(a, "fix")
    local composer = require("agent.composer")
    composer.show()
    vim.cmd("stopinsert")
    write("hi")
    local buf, calls = vim.api.nvim_get_current_buf(), #a.cli.calls
    press(keys)
    t.eq({ h.lines(buf), vim.fn.win_findbuf(buf), #a.cli.calls }, { { "" }, {}, calls })
  end)
end

at.test("undo brings back all of a text that <C-c> cancelled while typing", elsewhere, function (a)
  at.attach(a, "fix")
  local composer = require("agent.composer")
  composer.show()
  vim.cmd("stopinsert")
  press("ione two<C-c>")
  composer.show()
  vim.cmd("stopinsert")
  t.eq(text(), "")
  press("u")
  t.eq(text(), "one two")
end)

at.test("the composer names the last attached agent in a tab without one", elsewhere, function (a)
  at.attach(a, "fix")
  vim.cmd("tabfirst")
  require("agent.composer").show()
  t.ok(vim.startswith(vim.wo.winbar, " prompt to fix:"), vim.wo.winbar)
end)

at.test("the agent named is the one sent to, though another is attached last by then", elsewhere, function (a)
  at.attach(a, "fix")
  vim.cmd("tabfirst")
  require("agent.composer").show()
  write("hi")
  local win = vim.api.nvim_get_current_win()
  a.cli.answers["prompt fix -- hi"] = {}
  a.cli.answers["prompt other -- hi"] = {}
  vim.cmd("noautocmd tabnew")
  at.attach(a, "other")
  vim.cmd("noautocmd call win_gotoid(" .. win .. ")")
  t.ok(vim.startswith(vim.wo.winbar, " prompt to fix:"), vim.wo.winbar)
  press("<C-s>")
  at.eventually("nothing was sent", function () return vim.startswith(last_call(a), "prompt") end)
  t.eq(last_call(a), "prompt fix -- hi")
end)

at.test("asking for the composer from inside it names who gets the text now", elsewhere, function (a)
  require("agent.composer").show()
  local win = vim.api.nvim_get_current_win()
  vim.cmd("noautocmd tabnew")
  at.attach(a, "fix")
  vim.cmd("noautocmd call win_gotoid(" .. win .. ")")
  t.ok(vim.startswith(vim.wo.winbar, " no agent to send to:"), vim.wo.winbar)
  require("agent.composer").show()
  t.ok(vim.startswith(vim.wo.winbar, " prompt to fix:"), vim.wo.winbar)
end)

at.test("coming back to the composer names who gets the text now", elsewhere, function (a)
  at.attach(a, "fix")
  vim.cmd("tabfirst")
  require("agent.composer").show()
  local win = vim.api.nvim_get_current_win()
  at.attach(a, "other")
  vim.api.nvim_set_current_win(win)
  t.ok(vim.startswith(vim.wo.winbar, " prompt to other:"), vim.wo.winbar)
end)

at.test("without an agent the composer says so and keeps the text", function () return {} end, function (a)
  require("agent.composer").show()
  t.ok(vim.startswith(vim.wo.winbar, " no agent to send to:"), vim.wo.winbar)
  write("hi")
  press("<C-s>")
  t.eq(at.messages(), { "warn: no agent to send to. Attach one with <leader>ao or spawn with <leader>an" })
  t.eq(text(), "hi")
  t.eq(#a.cli.calls, 0)
end)

at.test("a refused prompt keeps the text and unlocks the composer", elsewhere, function (a)
  at.attach(a, "fix")
  a.cli.answers["prompt fix -- hi"] = fake_agent.REFUSED
  require("agent.composer").show()
  write("hi")
  press("<C-s>")
  t.eq(vim.bo.modifiable, false)
  at.told(REFUSED)
  t.eq(vim.bo.modifiable, true)
  t.eq(text(), "hi")
end)

at.test("a prompt refused after :w still counts as unsaved", elsewhere, function (a)
  at.attach(a, "fix")
  a.cli.answers["prompt fix -- hi"] = fake_agent.REFUSED
  require("agent.composer").show()
  write("hi")
  press(":w<CR>")
  at.told(REFUSED)
  t.eq(vim.bo.modified, true)
end)

at.test("what is typed while a prompt is sent is kept", elsewhere, function (a)
  local released = false
  at.attach(a, "fix")
  a.cli.answers["prompt fix -- hi"] = { after = function () return released end }
  require("agent.composer").show()
  write("hi")
  press("<C-s>")
  vim.bo.modifiable = true
  write("more")
  released = true
  at.told("info: sent. What was typed while sending is kept")
  t.eq(text(), "more")
end)

t.test("a directory two sessions share belongs to neither, unless a deeper one has it", function ()
  local sessions = { a = { name = "a", cwd = "/r" }, b = { name = "b", cwd = "/r" }, c = { name = "c", cwd = "/r/c" } }
  t.eq(host.containing(sessions, "/r/x"), nil)
  t.eq(h.must(host.containing(sessions, "/r/c/x"), "nothing contains it").name, "c")
end)

at.test("a prompt that may have arrived is kept, and says it may have", elsewhere, function (a)
  at.attach(a, "fix")
  a.cli.answers["prompt fix -- hi"] = { hangs = true }
  require("agent.composer").show()
  write("hi")
  press("<C-s>")
  at.told("warn: fix may have got it already. The text is kept, <C-s> sends it again.\n`agent prompt` timed out after 15s")
  t.eq(vim.bo.modifiable, true)
  t.eq(vim.bo.modified, true)
  t.eq(text(), "hi")
end)

--- Leaves an unfinished prompt in the composer.
---@param a tests.Attached
local function draft(a)
  at.attach(a, "fix")
  a.cli.answers["prompt fix -- hi"] = {}
  require("agent.composer").show()
  write("hi")
end

for where, move in pairs({ ["another window"] = "wincmd k", ["another tab"] = "tabnew" }) do
  at.test(":wa from " .. where .. " doesn't send an unfinished prompt", elsewhere, function (a)
    draft(a)
    local buf, calls = vim.api.nvim_get_current_buf(), #a.cli.calls
    vim.cmd(move)
    vim.cmd("wall")
    h.flush()
    t.eq(#a.cli.calls, calls)
    t.eq(vim.bo[buf].modified, true)
    t.eq(at.messages(), { KEPT })
  end)
end

at.test("a kept prompt is mentioned once until it changes or stops :wqa", elsewhere, function (a)
  draft(a)
  local buf = vim.api.nvim_get_current_buf()
  vim.o.autowrite = true
  vim.cmd("wincmd k")
  vim.cmd("silent !true")
  vim.cmd("silent !true")
  t.eq(at.messages(), { KEPT })
  vim.cmd("wqall")
  t.eq(at.messages(), { KEPT, KEPT })
  vim.cmd("silent !true")
  t.eq(#at.messages(), 2)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "hi there" })
  vim.cmd("silent !true")
  vim.o.autowrite = false
  t.eq(#at.messages(), 3)
  t.eq(vim.bo[buf].modified, true)
end)

at.test("the composer names nobody once the last agent ended", elsewhere, function (a)
  at.attach(a, "fix")
  at.exit("fix", 0)
  at.eventually("the terminal stayed", function () return #at.terminals() == 0 end)
  h.flush()
  require("agent.composer").show()
  t.ok(vim.startswith(vim.wo.winbar, " no agent to send to:"), vim.wo.winbar)
end)

at.test(":w in the composer sends, also after coming back to it", elsewhere, function (a)
  draft(a)
  local win = vim.api.nvim_get_current_win()
  vim.cmd("wincmd k")
  vim.api.nvim_set_current_win(win)
  press(":w<CR>")
  t.eq(last_call(a), "prompt fix -- hi")
  at.eventually("the text stayed", function () return text() == "" end)
end)

at.test(":wq in the composer sends and closes it", elsewhere, function (a)
  draft(a)
  local win = vim.api.nvim_get_current_win()
  press(":wq<CR>")
  t.eq(last_call(a), "prompt fix -- hi")
  t.eq(vim.api.nvim_win_is_valid(win), false)
end)

for _, keys in ipairs({ ":w!<CR>", ":%w<CR>", ":silent w<CR>", ":w | wincmd k<CR>", ":up<CR>", ":x<CR>", "ZZ", "<C-s>" }) do
  at.test(keys .. " in the composer sends", elsewhere, function (a)
    draft(a)
    local buf = vim.api.nvim_get_current_buf()
    press(keys)
    t.eq(last_call(a), "prompt fix -- hi")
    at.eventually("the text stayed", function () return h.lines(buf)[1] == "" end)
    t.eq(at.messages(), {})
  end)
end

for _, keys in ipairs({ ":!true<CR>", ":make<CR>", ":wa<CR>", ":w other.txt<CR>", ":w<C-c>:!true<CR>", ":w ++nope<CR>:wa<CR>" }) do
  at.test(keys .. " in the composer keeps the prompt unsent", elsewhere, function (a)
    vim.o.autowrite, vim.o.makeprg = true, "true"
    draft(a)
    local calls = #a.cli.calls
    pcall(press, keys)
    h.flush()
    vim.o.autowrite = false
    vim.cmd("set makeprg&")
    t.eq(#a.cli.calls, calls)
    t.eq({ text(), vim.bo.modified, at.messages() }, { "hi", true, { KEPT } })
  end)
end

at.test("autowrite right after :w in an empty composer doesn't send what is typed next", elsewhere, function (a)
  draft(a)
  local calls = #a.cli.calls
  write("")
  press(":w<CR>")
  h.flush()
  write("hi")
  vim.cmd("silent wall")
  t.eq({ #a.cli.calls, text() }, { calls, "hi" })
end)

---@param root string
---@return string[] paths of the reviews written there
local function written(root)
  return vim.fn.glob(root .. "/.agent-review*", false, true)
end

---@param path string
---@return string
local function contents(path)
  return table.concat(vim.fn.readfile(path), "\n")
end

--- Starts a review of the repo at `root` with an overview message and submits
--- it, up to the preview or whatever is shown instead.
---@param a    tests.Attached
---@param root string
---@return AgentReview
local function submit(a, root)
  vim.fn.system({ "git", "init", "-q", root })
  vim.fn.writefile({ "one" }, root .. "/file.txt")
  for _, path in ipairs(written(root)) do vim.fn.delete(path) end
  h.replace(vim.api, "nvim_echo", function () end)
  h.replace(vim.ui, "select", function (items, _, on_choice) on_choice(items[1]) end)
  vim.cmd.edit(vim.fn.fnameescape(root .. "/file.txt"))
  local review = require("agent.review")
  review.start()
  at.eventually("no review started", function () return review.status() ~= "" end)
  review.set_message()
  write("look at this")
  press("<C-s>")
  h.notified = {}
  local calls = #a.cli.calls
  review.submit()
  t.eq(written(root), {}, "written before the recipient was known")
  at.eventually("nobody was looked for", function () return #a.cli.calls > calls end)
  h.flush()
  return review
end

---@return string
local function preview_title()
  local config = vim.api.nvim_win_get_config(0)
  t.eq(config.relative, "editor", "no preview is open")
  local title = config.title
  assert(type(title) == "table", "the preview has no title")
  return table.concat(vim.tbl_map(function (chunk) return chunk[1] end, title))
end

--- The file the agent was told to read last.
---@param a    tests.Attached
---@param root string
---@return string path
local function told_to_read(a, root)
  local line = last_call(a)
  local path = h.must(line:match("^prompt fix %-%- Read `([^`]+)`"), "told to read nothing: " .. line)
  t.eq(line, ("prompt fix -- Read `%s`. It lists my review comments on your recent changes. Work through each one, then delete the file."):format(path))
  t.eq(vim.fs.dirname(path), root)
  return path
end

for _, keys in ipairs({ "q", "<Esc>", "<C-c>" }) do
  at.test(keys .. " closes the review preview without sending", elsewhere, function (a)
    submit(a, at.directory("wt/fix"))
    preview_title()
    local calls = #a.cli.calls
    press(keys)
    t.eq({ vim.api.nvim_win_get_config(0).relative, #a.cli.calls }, { "", calls })
  end)
end

at.test("a review goes to the session it is about, not the one the tab shows", elsewhere, function (a)
  local root = at.directory("wt/fix")
  at.attach(a, "other")
  local review = submit(a, root)
  t.eq(preview_title(), " review 1/1: ]/[ nav, <C-s> send all to fix, q/<C-c> cancel ")
  a.cli.answers[DELIVERY] = {}
  press("<C-s>")
  at.told("info: sent 0 comment(s) to fix")
  t.eq(written(root), { told_to_read(a, root) })
  t.ok(contents(told_to_read(a, root)):find("look at this", 1, true), "the review isn't in the file")
  t.eq(review.status(), "")
end)

at.test("git ignores the reviews, and what was ignored before stays so", elsewhere, function (a)
  local root = at.directory("wt/ignoring")
  vim.fn.system({ "git", "init", "-q", root })
  local exclude = root .. "/.git/info/exclude"
  vim.fn.writefile({ ".agent-review.md" }, exclude)
  a.cli.answers["plugin live --cwd"] = { out = "fix\t" .. root .. "\n" }
  a.cli.answers[DELIVERY] = {}
  for _ = 1, 2 do
    submit(a, root)
    press("<C-s>")
    at.told("info: sent 0 comment(s) to fix")
  end
  t.eq(vim.fn.systemlist({ "git", "-C", root, "status", "--porcelain" }), { "?? file.txt" })
  t.eq(vim.tbl_filter(function (line) return line ~= "" end, vim.fn.readfile(exclude)), { ".agent-review.md", ".agent-review-*" })
end)

at.test("a session reported through a symlink still gets its review", function ()
  at.directory("wt/linked")
  vim.uv.fs_symlink(at.directory("wt/linked"), vim.fn.getcwd() .. "/link")
  return at.running({ linked = vim.fn.getcwd() .. "/link" })
end, function (a)
  submit(a, at.directory("wt/linked"))
  t.eq(preview_title(), " review 1/1: ]/[ nav, <C-s> send all to linked, q/<C-c> cancel ")
end)

for why, answers in pairs({
  ["no session works there"] = elsewhere,
  ["two sessions work there"] = function ()
    return at.running({ one = at.directory("wt/lost"), fix = at.directory("wt/lost") })
  end
}) do
  at.test("a review asks who gets it when " .. why, answers, function (a)
    local root = at.directory("wt/lost")
    submit(a, root)
    t.eq(at.messages(), { ("warn: can't tell which session works in %s. Pick who gets the review"):format(root) })
    t.eq(h.must(a.pickers[1], "no picker opened").title, "send the review to")
    at.pick(a, "fix")
    t.eq(preview_title(), " review 1/1: ]/[ nav, <C-s> send all to fix, q/<C-c> cancel ")
    t.eq(written(root), {})
  end)
end

at.test("a review with no session running is kept", function () return at.running({}) end, function (a)
  local root = at.directory("wt/alone")
  local review = submit(a, root)
  at.told("warn: no sessions running to send the review to")
  t.eq(written(root), {})
  t.ok(review.status() ~= "", "the review ended")
end)

at.test("a review that is refused leaves no file and stays open", elsewhere, function (a)
  local root = at.directory("wt/fix")
  local review = submit(a, root)
  a.cli.answers[DELIVERY] = vim.tbl_extend("error", fake_agent.REFUSED, { runs = function () t.eq(#written(root), 1) end })
  press("<C-s>")
  at.told(REFUSED)
  h.flush()
  t.eq(written(root), {})
  t.ok(review.status() ~= "", "the review ended")
end)

at.test("a review that may have arrived keeps its file and can be sent again", elsewhere, function (a)
  local root = at.directory("wt/fix")
  local review = submit(a, root)
  a.cli.answers[DELIVERY] = fake_agent.SILENT
  press("<C-s>")
  at.told("warn: fix may have got it already. The review is kept, <leader>ars sends it again.\n" .. vim.trim(h.must(fake_agent.SILENT.err, "no error")))
  h.flush()
  local first = told_to_read(a, root)
  t.eq(written(root), { first })
  t.ok(review.status() ~= "", "the review ended")
  a.cli.answers[DELIVERY] = {}
  review.submit()
  at.eventually("no preview opened", function () return vim.api.nvim_win_get_config(0).relative == "editor" end)
  press("<C-s>")
  at.told("info: sent 0 comment(s) to fix")
  t.ok(told_to_read(a, root) ~= first, "the file was used again")
  t.eq(#written(root), 2)
end)

at.test("a review leaves the earlier ones as the agent has them", elsewhere, function (a)
  local root = at.directory("wt/fix")
  a.cli.answers[DELIVERY] = {}
  submit(a, root)
  press("<C-s>")
  at.told("info: sent 0 comment(s) to fix")
  local unread = told_to_read(a, root)
  vim.fn.writefile({ "edited by the agent" }, unread)
  local kept = root .. "/kept"
  vim.uv.fs_rename(unread, kept)
  submit(a, root)
  vim.uv.fs_rename(kept, unread)
  press("<C-s>")
  at.told("info: sent 0 comment(s) to fix")
  local second = told_to_read(a, root)
  t.ok(second ~= unread, "the file was used again")
  t.eq(vim.fn.readfile(unread), { "edited by the agent" })
end)

at.test("a review clears away the ones left for over a week, and nothing else", function ()
  return at.running({ fix = at.directory("wt/aged") })
end, function (a)
  local root = at.directory("wt/aged")
  submit(a, root)
  ---@param name string
  ---@param days integer
  local function aged(name, days)
    local at_s = os.time() - days * DAY_S
    vim.uv.fs_utime(root .. "/" .. name, at_s, at_s)
  end
  local kept = { ".agent-review-config", ".agent-review-1234567", ".agent-review-12345", ".agent-review-notes.", ".agent-review.md", "x.agent-review-aB3dE6" }
  for _, name in ipairs(vim.list_extend({ ".agent-review-aB3dE6", ".agent-review-recent" }, kept)) do
    vim.fn.writefile({ name == ".agent-review-config" and "x" or "# Review comments", "", "x" }, root .. "/" .. name)
    aged(name, 8)
  end
  aged(".agent-review-recent", 6)
  vim.fn.mkdir(root .. "/.agent-review-folder")
  aged(".agent-review-folder", 8)
  vim.uv.fs_symlink(root .. "/file.txt", root .. "/.agent-review-linked")
  local long_ago = os.time() - 8 * DAY_S
  vim.uv.fs_lutime(root .. "/.agent-review-linked", long_ago, long_ago)
  a.cli.answers[DELIVERY] = {}
  press("<C-s>")
  at.told("info: sent 0 comment(s) to fix")
  local left = { vim.fs.basename(told_to_read(a, root)), ".agent-review-recent", ".agent-review-folder", ".agent-review-linked" }
  vim.list_extend(left, kept)
  local names = vim.tbl_filter(function (name) return name:find("agent-review", 1, true) ~= nil end, vim.fn.readdir(root))
  table.sort(left)
  table.sort(names)
  t.eq(names, left)
end)

at.test("a file the agent deletes while the next review is refused stays deleted", elsewhere, function (a)
  local root, released = at.directory("wt/fix"), false
  submit(a, root)
  local earlier = root .. "/.agent-review.md"
  vim.fn.writefile({ "earlier" }, earlier)
  a.cli.answers[DELIVERY] = vim.tbl_extend("error", fake_agent.REFUSED, { after = function () return released end })
  press("<C-s>")
  vim.fn.delete(earlier)
  released = true
  at.told(REFUSED)
  h.flush()
  t.eq(written(root), {})
end)

for _, stop in ipairs({ "reset", "start" }) do
  at.test("a review can't be ended with " .. stop .. " while it is being sent", elsewhere, function (a)
    local released = false
    local review = submit(a, at.directory("wt/fix"))
    a.cli.answers[DELIVERY] = vim.tbl_extend("error", fake_agent.REFUSED, { after = function () return released end })
    press("<C-s>")
    review[stop]()
    t.eq(at.messages(), { "warn: review is being sent" })
    released = true
    at.told(REFUSED)
    h.flush()
    t.ok(review.status() ~= "", "the review ended")
    review[stop]()
    t.eq(review.status(), "")
  end, { "Ok" })
end

at.test("a preview that would open after the user moved on doesn't", elsewhere, function (a)
  local released = false
  a.cli.answers["plugin live --cwd"].after = function () return released end
  submit(a, at.directory("wt/fix"))
  vim.cmd("tabnew")
  local win = vim.api.nvim_get_current_win()
  released = true
  at.told("info: didn't open the review, since you moved on. <leader>ars asks again")
  t.eq(vim.api.nvim_get_current_win(), win)
end)
