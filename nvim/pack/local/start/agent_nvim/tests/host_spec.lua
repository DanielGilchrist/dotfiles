local t = require("t")
local h = require("helpers")
local fake_agent = require("fake_agent")
local host = require("agent.host")
local proc = require("agent.proc")

local REFUSAL = "Error: refusing to remove fix and its branch x: 3 uncommitted files, "
  .. "x has 2 unmerged commits (re-run with --force to discard)\n"
local LIVE = "plugin live --cwd"

--- Runs `fn` as a task and returns what it returned.
---@generic T, R
---@param fn async fun(...: T...): R...
---@param ... T...
---@return R...
local function wait(fn, ...)
  return vim.async.run(fn, ...):wait(3000)
end

---@param name string
---@return string path of a new directory
local function directory(name)
  local path = vim.fs.joinpath(vim.fn.getcwd(), name)
  vim.fn.mkdir(path, "p")
  return path
end

---@param what string
---@param cond fun(): boolean
local function eventually(what, cond)
  t.ok(vim.wait(3000, cond, 5), what)
end

---@return string?
local function last_message()
  local last = h.notified[#h.notified]
  return last and last.msg
end

--- Runs the rest of the test in `dir`.
---@param dir string
---@param fn  fun()
local function inside(dir, fn)
  local before = vim.fn.getcwd()
  vim.fn.chdir(dir)
  local ok, err = xpcall(fn, debug.traceback)
  vim.fn.chdir(before)
  if not ok then error(err, 0) end
end

t.test("a program's stdout is returned as printed", function ()
  t.eq({ wait(proc.run, { "printf", " a\n\n" }, { timeout_ms = 3000 }) }, { " a\n\n", "" })
end)

t.test("a program killed by a signal didn't succeed", function ()
  t.eq({ wait(proc.run, { "sh", "-c", "kill -9 $$" }, { timeout_ms = 3000 }) }, { nil, "`sh -c` was killed by signal 9", "failed" })
end)

t.test("the editor's API can be called once a program has run", function ()
  local fast = wait(function ()
    proc.run({ "true" }, { timeout_ms = 3000 })
    return vim.in_fast_event()
  end)
  t.eq(fast, false)
end)

t.test("a program runs in the directory it is given", function ()
  local dir = directory("elsewhere")
  local out = h.must(wait(proc.run, { "pwd" }, { timeout_ms = 3000, cwd = dir }), "pwd failed")
  t.eq(vim.uv.fs_realpath(vim.trim(out)), vim.uv.fs_realpath(dir))
end)

t.test("a program that runs too long is reported as timed out", function ()
  t.eq({ wait(proc.run, { "sleep", "5" }, { timeout_ms = 50 }) }, { nil, "`sleep 5` timed out after 0.05s", "failed" })
end)

t.test("a program that exits by itself when stopped still timed out", function ()
  local _, why = wait(proc.run, { "sh", "-c", "trap 'exit 3' TERM; sleep 1 & wait" }, { timeout_ms = 200 })
  t.eq(why, "`sh -c` timed out after 0.2s")
end)

t.test("a failure is the program's stderr, else its exit code", function ()
  t.eq({ wait(proc.run, { "sh", "-c", "echo out; echo broken >&2; exit 3" }, { timeout_ms = 3000 }) }, { nil, "broken", "failed" })
  t.eq({ wait(proc.run, { "sh", "-c", "exit 3" }, { timeout_ms = 3000 }) }, { nil, "`sh -c` exited with 3", "failed" })
end)

t.test("a program that isn't installed is reported without a source line", function ()
  local out, why, failure = wait(proc.run, { "no-such-program" }, { timeout_ms = 3000 })
  t.eq(out, nil)
  t.eq(failure, "never ran")
  why = h.must(why, "no reason")
  t.ok(vim.startswith(why, "couldn't run `no-such-program`: ENOENT"), why)
end)

t.test("a session's cwd is the one the CLI reports, when it still exists", function ()
  local here = directory("wt/repo/fix")
  fake_agent.install({ [LIVE] = { out = ("fix\t%s\ngone\t/no/such/dir\nunknown\t\n"):format(here) } })
  t.eq({ wait(host.sessions) }, {
    { fix = { name = "fix", cwd = here }, gone = { name = "gone" }, unknown = { name = "unknown" } }
  })
end)

t.test("no sessions isn't a failure", function ()
  fake_agent.install({ [LIVE] = {} })
  t.eq({ wait(host.sessions) }, { {} })
end)

t.test("a failure to list says why", function ()
  fake_agent.install({ [LIVE] = { hangs = true } })
  t.eq({ wait(host.sessions) }, { nil, "`agent plugin` timed out after 5s" })
end)

t.test("a session's cwd is normalised before depths are compared", function ()
  local outer = directory("wt/repo")
  local inner = directory("wt/repo/fix")
  fake_agent.install({ [LIVE] = { out = ("outer\t%s//////////\ninner\t%s\n"):format(outer, inner) } })
  local sessions = h.must(wait(host.sessions), "no sessions")
  t.eq(h.must(host.containing(sessions, inner .. "/src"), "nothing contains it").name, "inner")
  t.eq(h.must(sessions.outer, "outer is missing").cwd, outer)
end)

t.test("a directory belongs to the deepest session containing it", function ()
  local sessions = { unknown = { name = "unknown" } }
  ---@type table<string, string>
  local names = {}
  local cwd = "/r"
  for _, name in ipairs({ "a", "b", "c", "d", "e", "f" }) do
    cwd = cwd .. "/" .. name
    sessions[name] = { name = name, cwd = cwd }
    names[cwd] = name
  end
  ---@param dir string
  ---@return string?
  local function owner(dir)
    local live = host.containing(sessions, dir)
    return live and live.name
  end
  for dir, name in pairs(names) do
    t.eq(owner(dir), name)
    t.eq(owner(dir .. "/src"), name)
  end
  t.eq(owner("/r/a-two"), nil)
  t.eq(owner("/r"), nil)
end)

t.test("preparing reads the command after other output and runs in the cwd given", function ()
  local agent = fake_agent.install({
    ["attach fix --no-prompt --headless"] = {
      out = "agent: sent the prompt to fix\nheadless_session:fix\nheadless_cwd:/w/repo/fix\n"
        .. "headless_arg:agent\nheadless_arg:\nheadless_arg:a headless_session:b\n"
    }
  })
  t.eq({ wait(host.prepare, "attach", { "fix", "--no-prompt" }, "/w/repo") }, {
    { name = "fix", cwd = "/w/repo/fix", cmd = { "agent", "", "a headless_session:b" }, unlisted = true }
  })
  t.eq(agent.calls, { { line = "attach fix --no-prompt --headless", cwd = "/w/repo" } })
end)

t.test("preparing without a command in the output is a failure", function ()
  fake_agent.install({ ["repo --headless"] = { out = "headless_session:repo\nheadless_cwd:/r\n" } })
  local prepared, why = wait(host.prepare, "repo", {}, "/r")
  t.eq(prepared, nil)
  t.eq(why, "agent repo --headless printed no command:\nheadless_session:repo\nheadless_cwd:/r\n")
end)

t.test("attaching reads one argument per line", function ()
  fake_agent.install({ ["plugin argv fix"] = { out = "agent\nsession\na b\n" }, ["plugin argv none"] = {} })
  t.eq({ wait(host.attach_cmd, "fix") }, { { "agent", "session", "a b" } })
  t.eq({ wait(host.attach_cmd, "none") }, { nil, "agent plugin argv printed nothing" })
end)

t.test("sending says whether the text can have arrived", function ()
  fake_agent.install({
    ["prompt fix -- -hi"] = {},
    ["prompt slow -- hi"] = { hangs = true }
  })
  t.eq({ wait(host.send, "fix", "-hi") }, { "sent" })
  t.eq({ wait(host.send, "slow", "hi") }, { "unknown", "`agent prompt` timed out after 15s" })
end)

for why, answer in pairs({
  ["it refused"] = fake_agent.REFUSED,
  ["no such session runs"] = {
    code = 1,
    err = "Error: reaching fix: connecting to the host: No such file or directory (os error 2)\n\nCaused by:\n    connecting to the host: No such file or directory (os error 2)\n"
  },
  ["the text can't be a prompt"] = {
    code = 2, err = "error: invalid value 'hi' for '[TEXT]': prompt contains a control character ('\\u{1b}')\n"
  }
}) do
  t.test("nothing was sent when " .. why, function ()
    fake_agent.install({ ["prompt fix -- hi"] = answer })
    t.eq({ wait(host.send, "fix", "hi") }, { "refused", vim.trim(h.must(answer.err, "no error")) })
  end)
end

for why, answer in pairs({
  ["the host stays silent"] = fake_agent.SILENT,
  ["the connection breaks"] = { code = 1, err = "Error: typing into fix: talking to the host: Broken pipe (os error 32)\n" },
  ["the CLI fails without a word"] = { code = 101 }
}) do
  t.test("the text may have arrived when " .. why, function ()
    fake_agent.install({ ["prompt fix -- hi"] = answer })
    t.eq(wait(host.send, "fix", "hi"), "unknown")
  end)
end

t.test("a CLI that can't start sent nothing", function ()
  h.replace(vim, "system", function () error("ENOENT: no such file or directory", 0) end)
  t.eq({ wait(host.send, "fix", "hi") }, { "refused", "couldn't run `agent prompt`: ENOENT: no such file or directory" })
end)

t.test("only the CLI's refusals to lose work count as refusals", function ()
  ---@param answer tests.agent.Answer
  ---@return string
  local function kind(answer)
    fake_agent.install({ ["rm fix"] = answer })
    return wait(host.remove, "fix", "clean").kind
  end
  t.eq(kind({ out = "agent rm: removed fix\n" }), "removed")
  t.eq(kind({ code = 1, err = REFUSAL }), "refused")
  t.eq(kind({ code = 1, err = "agent: warning\n" .. REFUSAL }), "refused")
  t.eq(kind({ code = 1, err = "Error: would lose work: 1 uncommitted file\n" }), "refused")
  t.eq(kind({ code = 1, err = "Error: no agent or session named fix\n" }), "failed")
  t.eq(kind({ code = 1, err = "Error: git failed\n\nCaused by:\n    refusing to remove fix\n" }), "failed")
  t.eq(kind({ code = 1, err = 'Error: hook failed: "Error: refusing to remove fix"\n' }), "failed")
  t.eq(kind({ hangs = true }), "failed")
end)

---@class tests.Asked
---@field prompt  string
---@field default string The button Enter presses

---@class tests.Kill
---@field agent tests.Agent
---@field asked tests.Asked[]
---@field items agent.SessionItem[] What the picker offered

---@class tests.Dialog
---@field [1] string  message
---@field [2] string  buttons
---@field [3] integer default
---@field [4] string  type

--- Shows the dialog in an nvim of its own, which unlike this one has a UI and
--- so waits for input, and types `keys` there.
---@param dialog tests.Dialog
---@param keys   string[] The last must close the dialog
---@return integer choice
local function typed(dialog, keys)
  local nvim = vim.fn.jobstart({ vim.v.progpath, "--embed", "--headless", "-u", "NONE", "-i", "NONE" }, { rpc = true })
  vim.rpcrequest(nvim, "nvim_ui_attach", 80, 24, vim.empty_dict())
  vim.rpcnotify(nvim, "nvim_exec_lua", "vim.g.choice = vim.fn.confirm(...)", dialog)
  eventually("the dialog never opened", function () return vim.rpcrequest(nvim, "nvim_get_mode").mode == "r?" end)
  for _, key in ipairs(keys) do vim.rpcrequest(nvim, "nvim_input", key) end
  local choice = vim.rpcrequest(nvim, "nvim_get_var", "choice")
  vim.fn.jobstop(nvim)
  return choice
end

--- Kills the first session the picker offers, answering the confirmations in
--- turn. A reply is the label of the button to press, or the keys to type into
--- the real dialog.
---@param answers table<string, tests.agent.Answer>
---@param replies (string | string[])[]
---@return tests.Kill
local function kill_fix(answers, replies)
  answers[LIVE] = answers[LIVE] or { out = "fix\t\n" }
  ---@type tests.Kill
  local kill = { agent = fake_agent.install(answers), asked = {}, items = {} }
  h.replace(vim.fn, "confirm", function (prompt, buttons, default, kind)
    local labels = vim.split(buttons, "\n")
    table.insert(kill.asked, { prompt = prompt, default = labels[default] })
    local reply = h.must(replies[#kill.asked], "asked more than expected: " .. prompt)
    if type(reply) == "string" then return h.index_of(labels, reply) end
    return typed({ prompt, buttons, default, kind }, reply)
  end)
  ---@param opts { items: agent.SessionItem[], confirm: fun(picker: { close: fun() }, item: agent.SessionItem) }
  h.replace(Snacks, "picker", { pick = function (opts)
    kill.items = opts.items
    opts.confirm({ close = function () end }, h.must(opts.items[1], "nothing to pick"))
  end })
  require("agent").kill_agent()
  return kill
end

t.test("a kill that loses nothing never forces", function ()
  local kill = kill_fix({ ["rm fix"] = { out = "agent rm: removed fix\n" } }, { "Ok" })
  eventually("the kill never finished", function () return last_message() ~= nil end)
  h.flush()
  t.eq(h.notified, { { level = "info", msg = "agent rm: removed fix" } })
  t.eq(fake_agent.lines(kill.agent), { LIVE, "rm fix" })
  t.eq(#kill.asked, 1)
end)

t.test("a removal's warnings are shown", function ()
  kill_fix({
    ["rm fix"] = { out = "agent rm: removed fix\n", err = "agent rm: warning: deleting x: locked\n" }
  }, { "Ok" })
  eventually("the warning was never shown", function () return #h.notified == 2 end)
  t.eq(h.notified[2], { level = "warn", msg = "agent rm: warning: deleting x: locked" })
end)

--- Kills `fix`, which the CLI refuses, and types `keys` at the offer to discard.
---@param keys string[]
---@return tests.Kill
local function refused_kill(keys)
  local kill = kill_fix({
    ["rm fix"] = { code = 1, err = REFUSAL },
    ["rm fix --force"] = { out = "agent rm: removed fix and its branch x\n" }
  }, { "Ok", keys })
  eventually("the refusal was never shown", function () return #kill.asked == 2 end)
  return kill
end

t.test("a refused kill shows what would be lost and ! discards it", function ()
  local kill = refused_kill({ "!" })
  eventually("the kill never finished", function () return last_message() == "agent rm: removed fix and its branch x" end)
  t.eq(fake_agent.lines(kill.agent), { LIVE, "rm fix", "rm fix --force" })
  t.eq(kill.asked[2], { prompt = vim.trim(REFUSAL), default = "&Cancel" })
end)

for name, keys in pairs({
  Enter = { "<CR>" }, Esc = { "<Esc>" }, c = { "c" }, d = { "d", "<CR>" }, y = { "y", "<CR>" },
  ["a letter other than c"] = vim.list_extend(vim.split("abdefghijklmnopqrstuvwxyz", ""), { "<CR>" })
}) do
  t.test(name .. " at the offer to discard leaves the agent alone", function ()
    local kill = refused_kill(keys)
    h.flush()
    t.eq(fake_agent.lines(kill.agent), { LIVE, "rm fix" })
    t.eq(h.notified, {})
  end)
end

t.test("a kill that fails for another reason isn't offered to be forced", function ()
  local kill = kill_fix({ ["rm fix"] = { hangs = true } }, { "Ok" })
  eventually("the failure was never shown", function () return last_message() ~= nil end)
  t.eq(h.notified, { { level = "error", msg = "kill failed: `agent rm` timed out after 60s" } })
  t.eq(fake_agent.lines(kill.agent), { LIVE, "rm fix" })
  t.eq(#kill.asked, 1)
end)

t.test("a kill that isn't confirmed asks the CLI for nothing", function ()
  local kill = kill_fix({}, { "Cancel" })
  eventually("the kill was never confirmed", function () return #kill.asked == 1 end)
  h.flush()
  t.eq(fake_agent.lines(kill.agent), { LIVE })
end)

---@param worktree string
---@return tests.Agent agent, fun(): string[] titles of the pickers opened
local function opened_from(worktree)
  local agent = fake_agent.install({ [LIVE] = { out = ("fix\t%s\n"):format(worktree) } })
  local titles = {}
  h.replace(Snacks, "picker", { pick = function (opts) table.insert(titles, opts.title) end })
  require("agent").open_or_pick()
  return agent, function () return titles end
end

t.test("opening from inside a session's directory attaches that session, and offers the picker when that fails", function ()
  local worktree = directory("wt/repo/fix")
  inside(directory("wt/repo/fix/sub"), function ()
    local agent, titles = opened_from(worktree)
    eventually("nothing was attached", function () return #agent.calls == 2 end)
    t.eq(fake_agent.lines(agent), { LIVE, "plugin argv fix" })
    eventually("no picker opened", function () return #titles() == 1 end)
    local message = h.must(last_message(), "the failed attach was never shown")
    t.ok(vim.startswith(message, "can't attach fix"), message)
  end)
end)

t.test("opening from a session's own directory attaches that session, and offers the picker when that fails", function ()
  local worktree = directory("wt/repo/fix")
  inside(worktree, function ()
    local agent, titles = opened_from(worktree)
    eventually("nothing was attached", function () return #agent.calls == 2 end)
    t.eq(fake_agent.lines(agent), { LIVE, "plugin argv fix" })
    eventually("no picker opened", function () return #titles() == 1 end)
    local message = h.must(last_message(), "the failed attach was never shown")
    t.ok(vim.startswith(message, "can't attach fix"), message)
  end)
end)

t.test("a spawn runs in the cwd and leaves finding the repo to the CLI", function ()
  local dir = directory("not-a-repo")
  inside(dir, function ()
    local agent = fake_agent.install({ ["repo --headless"] = { code = 1, err = "Error: not inside a git repository (pass --repo)\n" } })
    require("agent").new_repo_session()
    eventually("the failure was never shown", function () return last_message() ~= nil end)
    t.eq(agent.calls, { { line = "repo --headless", cwd = vim.fn.getcwd() } })
    t.eq(last_message(), "agent spawn failed: Error: not inside a git repository (pass --repo)")
  end)
end)
