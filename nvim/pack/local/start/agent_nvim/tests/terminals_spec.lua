local t = require("t")
local h = require("helpers")
local at = require("attached")
local fake_agent = require("fake_agent")
local repos = require("review_repo")
require("review_unified")

local LIVE = "plugin live --cwd"
local REFUSAL = "Error: refusing to remove fix: 1 uncommitted file"

---@param name string
---@return integer
local function tabs_named(name)
  return #vim.tbl_filter(function (tab) return vim.t[tab].tabname == name end, vim.api.nvim_list_tabpages())
end

---@return table<string, tests.agent.Answer>
local function elsewhere()
  return at.running({ fix = at.directory("wt/fix"), other = at.directory("wt/other") })
end

--- Sessions in the directory the tests run in, which split into the tab.
---@return table<string, tests.agent.Answer>
local function here()
  return at.running({ fix = vim.fn.getcwd(), two = vim.fn.getcwd() })
end

at.test("an agent elsewhere gets one tab, named after it", elsewhere, function (a)
  at.attach(a, "fix")
  t.eq(#vim.api.nvim_list_tabpages(), 2)
  t.eq(vim.t.tabname, "fix")
  t.eq(vim.fn.getcwd(), at.directory("wt/fix"))
  vim.cmd("tabfirst")
  a.agent.toggle()
  t.eq(at.seen(), { "fix" })
  t.eq(#vim.api.nvim_list_tabpages(), 2)
end)

at.test("attaching again after a failure reuses the tab and clears the failed terminal", elsewhere, function (a)
  at.attach(a, "fix")
  local tab = vim.api.nvim_get_current_tabpage()
  at.exit("fix", 3)
  at.told("warn: attach fix exited with 3")
  t.eq(#at.terminals(), 1, "the error went away")
  vim.cmd("tabfirst")
  at.attach(a, "fix")
  t.eq(vim.api.nvim_get_current_tabpage(), tab)
  t.eq(tabs_named("fix"), 1)
  t.eq(#at.terminals(), 1)
end)

at.test("attaching again works when only the failed terminal is left in the tab", elsewhere, function (a)
  at.attach(a, "fix")
  at.exit("fix", 3)
  at.told("warn: attach fix exited with 3")
  vim.cmd("only")
  vim.api.nvim_win_set_buf(0, h.must(at.terminal_of("fix"), "the error went away"))
  vim.cmd("tabfirst")
  at.attach(a, "fix")
  h.flush()
  t.eq(at.seen(), { "fix" })
  t.eq(#vim.api.nvim_tabpage_list_wins(0), 2)
end)

at.test("a tab stops being an agent's once its terminal is gone", elsewhere, function (a)
  at.attach(a, "fix")
  at.exit("fix", 3)
  at.told("warn: attach fix exited with 3")
  a.agent.send_choice(1)
  at.told("warn: no agent is shown in this tab to answer")
end)

at.test("a second agent in a tab takes the place of the first", here, function (a)
  at.attach(a, "fix")
  at.attach(a, "two")
  t.eq(at.seen(), { "two" })
  t.eq(at.client_runs("fix"), true)
  a.agent.toggle()
  t.eq(at.seen(), {})
  a.agent.toggle()
  t.eq(at.seen(), { "two" })
  at.attach(a, "fix")
  t.eq(at.seen(), { "fix" })
  t.eq(#at.terminals(), 2)
end)

at.test("an agent whose tab was closed opens again without asking the CLI", elsewhere, function (a)
  at.attach(a, "fix")
  local calls = #a.cli.calls
  vim.cmd("tabclose")
  a.agent.toggle()
  t.eq(at.seen(), { "fix" })
  t.eq(vim.t.tabname, "fix")
  t.eq(#a.cli.calls, calls)
end)

at.test("a tab goes back to the agent it was opened for when the one that took it ends", function ()
  return at.running({ fix = at.directory("wt/fix"), guest = at.directory("wt/fix") })
end, function (a)
  at.attach(a, "fix")
  at.attach(a, "guest")
  t.eq(at.seen(), { "guest" })
  at.exit("guest", 0)
  at.eventually("the terminal stayed", function () return #at.terminals() == 1 end)
  h.flush()
  t.eq(#vim.api.nvim_list_tabpages(), 2)
  a.agent.toggle()
  t.eq(at.seen(), { "fix" })
end)

at.test("a tab taken by another agent outlives the one it was opened for", function ()
  return at.running({ fix = at.directory("wt/fix"), guest = at.directory("wt/fix") })
end, function (a)
  at.attach(a, "fix")
  at.attach(a, "guest")
  at.exit("fix", 0)
  at.eventually("the terminal stayed", function () return #at.terminals() == 1 end)
  h.flush()
  t.eq(#vim.api.nvim_list_tabpages(), 2)
  t.eq(at.seen(), { "guest" })
end)

at.test("a client that exits with 0 takes its tab with it", elsewhere, function (a)
  at.attach(a, "fix")
  at.exit("fix", 0)
  at.eventually("the tab stayed", function () return #vim.api.nvim_list_tabpages() == 1 end)
  t.eq(at.terminals(), {})
  t.eq(h.notified, {})
end)

at.test("a client that exits with 0 leaves the tab it was split into", here, function (a)
  vim.cmd("tabnew")
  at.attach(a, "fix")
  at.exit("fix", 0)
  at.eventually("the terminal stayed", function () return #at.terminals() == 0 end)
  h.flush()
  t.eq(#vim.api.nvim_list_tabpages(), 2)
  t.eq(h.notified, {})
end)

at.test("leaving an agent's tab with only its terminal closes the tab", elsewhere, function (a)
  at.attach(a, "fix")
  vim.cmd("quit")
  at.eventually("the tab stayed", function () return #vim.api.nvim_list_tabpages() == 1 end)
end)

--- Kills the agent named in the picker opened next.
---@param a    tests.Attached
---@param name string
local function kill(a, name)
  local before = #a.pickers
  a.agent.kill_agent()
  at.eventually("no picker opened", function () return #a.pickers > before end)
  at.pick(a, name)
end

--- Has `line` end the client of fix the way a removal does, answering once
--- the terminal has closed.
---@param a      tests.Attached
---@param line   string
---@param answer tests.agent.Answer
local function ends_client(a, line, answer)
  local closed = false
  answer.runs = function ()
    a.cli.answers["plugin live --cwd"] = {}
    vim.api.nvim_create_autocmd("TermClose", {
      buffer = at.terminal_of("fix"),
      callback = function () vim.schedule(function () closed = true end) end
    })
    at.exit("fix", 129)
  end
  answer.after = function () return closed end
  a.cli.answers[line] = answer
end

for where, answers in pairs({ ["in its own tab"] = elsewhere, ["split into the user's tab"] = here }) do
  at.test("killing an agent " .. where .. " leaves no terminal and warns of nothing", answers, function (a)
    vim.cmd("tabnew")
    local tab = vim.api.nvim_get_current_tabpage()
    at.attach(a, "fix")
    ends_client(a, "rm fix", { out = "agent rm: removed fix\n" })
    kill(a, "fix")
    at.told("info: agent rm: removed fix")
    h.flush()
    t.eq(at.messages(), { "info: agent rm: removed fix" })
    t.eq(at.terminals(), {})
    t.eq(vim.api.nvim_list_tabpages()[2], tab)
    t.eq(#vim.api.nvim_list_tabpages(), 2)
    t.eq(#vim.api.nvim_tabpage_list_wins(tab), 1)
  end, { "Ok" })
end

at.test("a killed agent whose client outlives the answer leaves no terminal either", here, function (a)
  at.attach(a, "fix")
  a.cli.answers["rm fix"] = { out = "agent rm: removed fix\n" }
  kill(a, "fix")
  at.told("info: agent rm: removed fix")
  h.flush()
  t.eq(at.terminals(), {})
  t.eq(at.messages(), { "info: agent rm: removed fix" })
end, { "Ok" })

at.test("killing an agent clears the terminal of a failed attach", here, function (a)
  at.attach(a, "fix")
  at.exit("fix", 3)
  at.told("warn: attach fix exited with 3")
  a.cli.answers["rm fix"] = { out = "agent rm: removed fix\n" }
  kill(a, "fix")
  at.told("info: agent rm: removed fix")
  t.eq(at.terminals(), {})
end, { "Ok" })

for what, answer in pairs({
  refused = { code = 1, err = REFUSAL .. "\n" },
  failed = { code = 1, err = "Error: git failed\n" }
}) do
  at.test("a kill that " .. what .. " leaves the terminal usable", elsewhere, function (a)
    at.attach(a, "fix")
    a.cli.answers["rm fix"] = vim.deepcopy(answer)
    kill(a, "fix")
    at.eventually("the answer was never shown", function () return #a.asked == 2 or #h.notified == 1 end)
    h.flush()
    t.eq(at.seen(), { "fix" })
    t.eq(at.client_runs("fix"), true)
    at.exit("fix", 4)
    at.told("warn: attach fix exited with 4")
  end, { "Ok", "&Cancel" })

  at.test("a kill that " .. what .. " after ending the session leaves no terminal", elsewhere, function (a)
    at.attach(a, "fix")
    ends_client(a, "rm fix", vim.deepcopy(answer))
    kill(a, "fix")
    at.eventually("the answer was never shown", function () return #a.asked == 2 or #h.notified == 1 end)
    h.flush()
    t.eq(at.terminals(), {})
    t.eq(#vim.tbl_filter(function (note) return note.level == "warn" end, h.notified), 0)
  end, { "Ok", "&Cancel" })
end

for how, live in pairs({ ["ends"] = {}, ["ends while another runs"] = { out = "other\t\n" } }) do
  at.test("an agent whose session " .. how .. " elsewhere leaves no terminal and warns of nothing", elsewhere, function (a)
    at.attach(a, "fix")
    a.cli.answers["plugin live --cwd"] = live
    at.exit("fix", 129)
    at.eventually("the terminal stayed", function () return #at.terminals() == 0 end)
    h.flush()
    t.eq(#vim.api.nvim_list_tabpages(), 1)
    t.eq(h.notified, {})
  end)
end

at.test("a client that fails when the CLI can't say what runs keeps its error", elsewhere, function (a)
  at.attach(a, "fix")
  a.cli.answers["plugin live --cwd"] = { code = 1, err = "Error: no host\n" }
  at.exit("fix", 129)
  at.told("warn: attach fix exited with 129")
  t.eq(at.seen(), { "fix" })
end)

at.test("attaching again while the CLI is asked about the failed client keeps the new one", elsewhere, function (a)
  at.attach(a, "fix")
  local sessions, released = a.cli.answers["plugin live --cwd"], false
  a.cli.answers["plugin live --cwd"] = { after = function () return released end }
  local calls = #a.cli.calls
  at.exit("fix", 129)
  at.eventually("the CLI was never asked", function () return #a.cli.calls > calls end)
  a.cli.answers["plugin live --cwd"] = sessions
  at.attach(a, "fix")
  released = true
  vim.wait(50)
  t.eq(at.seen(), { "fix" })
  t.eq(at.client_runs("fix"), true)
  t.eq(#at.terminals(), 1)
  t.eq(h.notified, {})
end)

for how, unseen in pairs({
  ["hidden by a toggle"] = function (a) a.agent.toggle() end,
  ["left without a tab"] = function () vim.cmd("tabclose") end
}) do
  at.test("a client that fails while " .. how .. " leaves no terminal", elsewhere, function (a)
    at.attach(a, "fix")
    unseen(a)
    at.exit("fix", 3)
    at.told("warn: attach fix exited with 3")
    t.eq(at.terminals(), {})
  end)
end

at.test("a terminal moved to a tab of its own is toggled and found there", elsewhere, function (a)
  at.attach(a, "fix")
  local first = vim.api.nvim_get_current_tabpage()
  local buf = h.must(at.terminal_of("fix"), "no terminal")
  vim.api.nvim_set_current_win(h.must(vim.fn.win_findbuf(buf)[1], "no window"))
  vim.cmd("wincmd T")
  vim.cmd("stopinsert")
  local moved = vim.api.nvim_get_current_tabpage()
  t.ok(moved ~= first, "it didn't move")
  a.cli.answers["plugin choice fix 3"] = {}
  a.agent.send_choice(3)
  t.eq(vim.list_contains(fake_agent.lines(a.cli), "plugin choice fix 3"), true)
  vim.api.nvim_set_current_tabpage(first)
  a.agent.toggle()
  t.eq(vim.api.nvim_get_current_tabpage(), moved)
  vim.cmd("topleft vnew")
  a.agent.toggle()
  t.eq(at.seen(), {})
  a.agent.toggle()
  t.eq(vim.api.nvim_get_current_tabpage(), moved)
  t.eq(at.seen(), { "fix" })
  t.eq(at.seen(first), {})
end)

at.test("picking an agent whose terminal was toggled off here shows it", elsewhere, function (a)
  at.attach(a, "fix")
  a.agent.toggle()
  t.eq(at.seen(), {})
  at.attach(a, "fix")
  t.eq(#vim.api.nvim_list_tabpages(), 2)
  t.eq(#at.terminals(), 1)
  t.ok(vim.bo.buftype ~= "terminal", "the cursor is in the terminal")
end)

at.test("<C-.> goes to the agent gone to last, not the one opened last", elsewhere, function (a)
  at.attach(a, "fix")
  at.attach(a, "other")
  at.attach(a, "fix")
  vim.cmd("tabfirst")
  a.agent.toggle()
  t.eq(at.seen(), { "fix" })
end)

at.test("the agent the tab shows is offered first", elsewhere, function (a)
  at.attach(a, "other")
  local before = #a.pickers
  a.agent.kill_agent()
  at.eventually("no picker opened", function () return #a.pickers > before end)
  local items = h.must(a.pickers[#a.pickers], "no picker").items
  t.eq(vim.tbl_map(function (item) return item.text end, items), { "(current) other", "fix" })
end)

--- A spawn whose answer is held back until `release` is called.
---@param cwd string
---@return tests.agent.Answer answer, fun() release
local function held_spawn(cwd)
  local released = false
  local answer = at.prepared("new", cwd)
  answer.after = function () return released end
  return answer, function () released = true end
end

for how, move in pairs({ ["another tab"] = "tabnew", ["another window"] = "split" }) do
  at.test("a spawn that finishes after the user went to " .. how .. " waits for <C-.>", elsewhere, function (a)
    local answer, release = held_spawn(at.directory("wt/new"))
    a.cli.answers["repo --headless"] = answer
    a.agent.new_repo_session()
    vim.cmd(move)
    local win, tabs = vim.api.nvim_get_current_win(), #vim.api.nvim_list_tabpages()
    release()
    at.told("info: new is ready, <C-.> opens it")
    h.flush()
    t.eq(vim.api.nvim_get_current_win(), win)
    t.eq(#vim.api.nvim_list_tabpages(), tabs)
    t.eq(at.terminals(), {})
    a.agent.toggle()
    t.eq(at.seen(), { "new" })
    t.eq(vim.t.tabname, "new")
  end)
end

at.test("<C-.> opens a waiting agent from another agent's tab, then toggles again", elsewhere, function (a)
  local answer, release = held_spawn(at.directory("wt/new"))
  a.cli.answers["repo --headless"] = answer
  a.agent.new_repo_session()
  vim.cmd("tabnew")
  at.attach(a, "fix")
  release()
  at.told("info: new is ready, <C-.> opens it")
  a.agent.toggle()
  t.eq(at.seen(), { "new" })
  a.agent.toggle()
  t.eq(at.seen(), {})
end)

at.test("a spawn whose user stayed opens at once", elsewhere, function (a)
  local answer, release = held_spawn(at.directory("wt/new"))
  a.cli.answers["repo --headless"] = answer
  a.agent.new_repo_session()
  release()
  at.eventually("it never opened", function () return vim.deep_equal(at.seen(), { "new" }) end)
end)

at.test("a new agent whose client fails at once keeps its error", elsewhere, function (a)
  local answer, release = held_spawn(at.directory("wt/new"))
  a.cli.answers["repo --headless"] = answer
  a.agent.new_repo_session()
  release()
  at.eventually("it never opened", function () return at.client_runs("new") end)
  at.exit("new", 1)
  at.told("warn: attach new exited with 1")
  h.flush()
  t.eq(at.seen(), { "new" })
end)

at.test("a spawned agent that ran for a while and is removed elsewhere leaves no terminal and warns of nothing", elsewhere, function (a)
  a.cli.answers["repo --headless"] = at.prepared("new", at.directory("wt/new"))
  a.agent.new_repo_session()
  at.eventually("it never opened", function () return at.client_runs("new") end)
  local now = vim.uv.now
  h.replace(vim.uv, "now", function () return now() + 60000 end)
  at.exit("new", 143)
  at.eventually("the terminal stayed", function () return #at.terminals() == 0 end)
  h.flush()
  t.eq(#vim.api.nvim_list_tabpages(), 1)
  t.eq(at.messages(), { "info: spawned new (also in the `agent` TUI)" })
end)

at.test("an agent killed and started again under its name keeps the error of a client that fails", elsewhere, function (a)
  at.attach(a, "fix")
  a.cli.answers["rm fix"] = { out = "agent rm: removed fix\n", runs = function () a.cli.answers[LIVE] = {} end }
  kill(a, "fix")
  at.told("info: agent rm: removed fix")
  a.cli.answers["repo --headless"] = at.prepared("fix", at.directory("wt/fix"))
  a.agent.new_repo_session()
  at.eventually("it never opened", function () return at.client_runs("fix") end)
  at.exit("fix", 1)
  at.told("warn: attach fix exited with 1")
  h.flush()
  t.eq(at.seen(), { "fix" })
end, { "Ok" })

at.test("an agent opened long after it became ready keeps the error of a client that fails", elsewhere, function (a)
  local released = false
  a.cli.answers["plugin argv fix"].after = function () return released end
  a.agent.open_or_pick()
  at.eventually("no picker opened", function () return #a.pickers == 1 end)
  at.pick(a, "fix")
  vim.cmd("tabnew")
  released = true
  at.told("info: fix is ready, <C-.> opens it")
  a.cli.answers[LIVE] = {}
  a.agent.toggle()
  at.exit("fix", 1)
  at.told("warn: attach fix exited with 1")
  t.eq(at.seen(), { "fix" })
end)

at.test("opening in an agent's own directory attaches it, and offers the picker when pressed again", function ()
  return at.running({ fix = vim.fn.getcwd() })
end, function (a)
  a.agent.open_or_pick()
  at.eventually("it never opened", function () return at.client_runs("fix") end)
  t.eq({ at.seen(), #a.pickers }, { { "fix" }, 0 })
  a.agent.open_or_pick()
  at.eventually("no picker opened", function () return #a.pickers == 1 end)
end)

at.test("opening in an agent's own directory offers the picker while its client's error shows", function ()
  return at.running({ fix = vim.fn.getcwd() })
end, function (a)
  at.attach(a, "fix")
  t.eq(#a.pickers, 0)
  at.exit("fix", 3)
  at.told("warn: attach fix exited with 3")
  a.agent.open_or_pick()
  at.eventually("no picker opened", function () return #a.pickers == 1 end)
end)

at.test("opening in the agent this Neovim runs in offers the picker", function ()
  return at.running({ fix = vim.fn.getcwd() })
end, function (a)
  h.replace(vim.env, "AGENT_SESSION", "fix")
  a.agent.open_or_pick()
  at.eventually("no picker opened", function () return #a.pickers == 1 end)
  t.eq(at.terminals(), {})
end)

at.test("an attach that finishes after the user moved on opens nothing", elsewhere, function (a)
  local released = false
  a.cli.answers["plugin argv fix"].after = function () return released end
  a.agent.open_or_pick()
  at.eventually("no picker opened", function () return #a.pickers == 1 end)
  at.pick(a, "fix")
  at.eventually("nothing was attached", function () return #a.cli.calls == 2 end)
  vim.cmd("tabnew")
  local win = vim.api.nvim_get_current_win()
  released = true
  at.told("info: fix is ready, <C-.> opens it")
  t.eq(vim.api.nvim_get_current_win(), win)
  t.eq(at.terminals(), {})
end)

at.test("lists that arrive after the user moved on don't open", elsewhere, function (a)
  local released = false
  a.cli.answers["plugin live --cwd"].after = function () return released end
  a.agent.open_or_pick()
  a.agent.kill_agent()
  vim.cmd("tabnew")
  released = true
  at.told("info: didn't open the session list, since you moved on. <leader>ao asks again")
  at.told("info: didn't open the list of agents to kill, since you moved on. <leader>ak asks again")
  t.eq(#a.pickers, 0)
end)

at.test("a scrollback that arrives after the user moved on doesn't open", elsewhere, function (a)
  local released = false
  at.attach(a, "fix")
  a.cli.answers["dump fix --scrollback --plain"] = { out = "x\n", after = function () return released end }
  a.agent.edit_scrollback()
  vim.cmd("tabnew")
  local tabs = #vim.api.nvim_list_tabpages()
  released = true
  at.told("info: didn't open the scrollback of fix, since you moved on. <leader>ab asks again")
  t.eq(#vim.api.nvim_list_tabpages(), tabs)
end)

at.test("a menu answer goes only to the agent that can be seen here", elsewhere, function (a)
  at.attach(a, "fix")
  a.cli.answers["plugin choice fix 3"] = {}
  a.agent.send_choice(3)
  t.eq(vim.list_contains(fake_agent.lines(a.cli), "plugin choice fix 3"), true)
  local calls = #a.cli.calls
  a.agent.toggle()
  a.agent.send_choice(3)
  vim.cmd("tabfirst")
  a.agent.send_choice(3)
  t.eq(#a.cli.calls, calls)
  t.eq(at.messages(), {
    "warn: no agent is shown in this tab to answer", "warn: no agent is shown in this tab to answer"
  })
end)

at.test("an agent that becomes ready while its client runs here is gone to", elsewhere, function (a)
  local answer, release = held_spawn(at.directory("wt/fix"))
  answer.out = h.must(answer.out, "no output"):gsub("session:new", "session:fix")
  a.cli.answers["repo --headless"] = answer
  at.attach(a, "fix")
  vim.cmd("tabfirst")
  a.agent.new_repo_session()
  release()
  at.eventually("it was never gone to", function () return vim.deep_equal(at.seen(), { "fix" }) end)
  t.eq(#at.terminals(), 1)
end)

at.test("<C-.> doesn't open a waiting agent the user went to already", elsewhere, function (a)
  local answer, release = held_spawn(at.directory("wt/fix"))
  answer.out = h.must(answer.out, "no output"):gsub("session:new", "session:fix")
  a.cli.answers["repo --headless"] = answer
  at.attach(a, "fix")
  a.agent.new_repo_session()
  vim.cmd("tabnew")
  release()
  at.told("info: fix is ready, <C-.> opens it")
  at.attach(a, "fix")
  a.agent.toggle()
  t.eq(at.seen(), {})
end)

at.test("<C-.> doesn't open an agent whose session ended after it became ready", elsewhere, function (a)
  local answer, release = held_spawn(at.directory("wt/new"))
  a.cli.answers["repo --headless"] = answer
  a.agent.new_repo_session()
  vim.cmd("tabnew")
  release()
  at.told("info: new is ready, <C-.> opens it")
  vim.fn.delete(at.directory("wt/new"), "rf")
  local tabs = #vim.api.nvim_list_tabpages()
  a.agent.toggle()
  at.eventually("no picker opened", function () return #a.pickers == 1 end)
  t.eq(#vim.api.nvim_list_tabpages(), tabs)
  t.eq(at.terminals(), {})
end)

at.test("<C-.> forgets a waiting agent that is killed", function ()
  local answers = elsewhere()
  answers["rm fix"] = { out = "agent rm: removed fix\n" }
  return answers
end, function (a)
  local released = false
  a.cli.answers["plugin argv fix"].after = function () return released end
  a.agent.open_or_pick()
  at.eventually("no picker opened", function () return #a.pickers == 1 end)
  at.pick(a, "fix")
  vim.cmd("tabnew")
  released = true
  at.told("info: fix is ready, <C-.> opens it")
  kill(a, "fix")
  at.told("info: agent rm: removed fix")
  local pickers = #a.pickers
  a.agent.toggle()
  at.eventually("no picker opened", function () return #a.pickers > pickers end)
  t.eq(at.terminals(), {})
end, { "Ok" })

at.test("leaving an agent shows what changed on disk, without a word or a jump", here, function (a)
  local lines = {}
  for i = 1, 100 do lines[i] = "line " .. i end
  local theirs = vim.list_slice(lines)
  theirs[90] = "theirs"
  local hidden = h.open("hidden.lua", lines)
  local mine = h.open("mine.lua", { "one" })
  vim.api.nvim_buf_set_lines(mine, 0, -1, false, { "mine" })
  local pending = h.open("pending.lua", { "one", "two" })
  h.run("generate", "x", "@@ replace lines 2-2 # one\ntwo2\n")
  vim.cmd("silent write")
  local gone = h.open("gone.lua", { "one" })
  local seen, win = h.open("seen.lua", lines), vim.api.nvim_get_current_win()
  vim.cmd("20,30fold")
  h.cursor(60, 2)
  vim.cmd("normal! zt")
  h.notified = {}
  at.attach(a, "fix")
  vim.api.nvim_set_current_win(h.must(vim.fn.win_findbuf(h.must(at.terminal_of("fix"), "no terminal"))[1], "no window"))
  h.file("hidden.lua", theirs)
  h.file("seen.lua", theirs)
  h.file("mine.lua", { "theirs", "too" })
  h.file("pending.lua", { "theirs", "too" })
  vim.fn.delete("gone.lua")
  local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  local posted = {}
  local on_post = vim.api.nvim_create_autocmd("FileChangedShellPost", { callback = function (ev) table.insert(posted, ev.buf) end })
  vim.cmd("messages clear")
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_del_autocmd(on_post)
  h.flush()
  t.eq({ h.lines(hidden), h.lines(seen), posted }, { theirs, theirs, { hidden, seen } })
  t.eq({ h.lines(mine), h.lines(pending), h.lines(gone) }, { { "mine" }, { "one", "two2" }, { "one" } })
  t.eq({ vim.fn.winsaveview(), vim.fn.foldclosed(25), vim.fn.foldclosedend(25) }, { view, 20, 30 })
  t.eq({ at.messages(), vim.fn.execute("messages") }, { {}, "" })
end)

at.test("the comparison and the comments follow what changed while in an agent", here, function (a)
  local repo = repos.new()
  repo:write("a.lua", "1\n2\n3\n4\n5\n")
  repo:commit("one")
  repo:write("a.lua", "1\n2\n3\n4\nfive\n")
  h.replace(vim.api, "nvim_echo", function () end)
  h.replace(vim.ui, "select", function (items, _, on_choice) on_choice(items[1]) end)
  vim.cmd.edit(vim.fn.fnameescape(repo.root .. "/a.lua"))
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local review = require("agent.review")
  review.start()
  at.eventually("no review started", function () return review.status() ~= "" end)
  review.add_comment({ range = { 5, 5 } })
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "why" })
  vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "xt", false)
  local notes = vim.api.nvim_get_namespaces()["agent_review"]
  ---@param ns integer
  ---@return integer[] distinct rows
  local function rows(ns)
    return vim.list.unique(vim.tbl_map(function (m) return m[2] end, h.extmarks(buf, ns)))
  end
  local changes = require("unified.config").ns_id
  at.eventually("no comparison", function () return #rows(changes) > 0 end)
  t.eq({ rows(notes), rows(changes) }, { { 4 }, { 4 } })
  at.attach(a, "fix")
  vim.api.nvim_set_current_win(h.must(vim.fn.win_findbuf(h.must(at.terminal_of("fix"), "no terminal"))[1], "no window"))
  repo:write("a.lua", "new\n1\n2\n3\n4\nfive\n")
  vim.api.nvim_set_current_win(win)
  at.eventually("the marks stayed", function () return vim.deep_equal({ rows(notes), rows(changes) }, { { 5 }, { 0, 5 } }) end)
  review.reset()
end)
