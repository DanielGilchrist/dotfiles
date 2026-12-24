--- Agents attached in real terminals, whose clients exit when told to.
local h = require("helpers")
local t = require("t")
local fake_agent = require("fake_agent")

local LIVE = "plugin live --cwd"

vim.opt.runtimepath:append("~/.local/share/nvim/lazy/snacks.nvim")
local stub = _G.Snacks
local real = require("snacks")
_G.Snacks = stub

---@class tests.Attached
---@field cli     tests.Agent
---@field agent   Agent
---@field pickers { title: string, items: agent.PickItem[], confirm: fun(picker: table, item: agent.PickItem) }[]
---@field asked   string[] The confirmations shown

local M = {}

---@param what string
---@param cond fun(): boolean
function M.eventually(what, cond)
  t.ok(vim.wait(3000, cond, 5), what)
end

---@param name string
---@return string path of a new directory
function M.directory(name)
  local path = vim.fs.joinpath(vim.fn.getcwd(-1, -1), name)
  vim.fn.mkdir(path, "p")
  return path
end

---@param name string
---@return tests.agent.Answer
function M.client(name)
  return { out = "sh\n-c\necho " .. name .. "; read s; exit $s\n" }
end

--- The answer to a spawn of `name`.
---@param name string
---@param cwd  string
---@return tests.agent.Answer
function M.prepared(name, cwd)
  return {
    out = ("headless_session:%s\nheadless_cwd:%s\nheadless_arg:sh\nheadless_arg:-c\nheadless_arg:echo %s; read s; exit $s\n"):format(name, cwd, name)
  }
end

--- The answers for sessions running in the given directories.
---@param sessions table<string, string>
---@return table<string, tests.agent.Answer>
function M.running(sessions)
  local answers, lines = {}, {}
  for name, cwd in pairs(sessions) do
    table.insert(lines, name .. "\t" .. cwd .. "\n")
    answers["plugin argv " .. name] = M.client(name)
  end
  table.sort(lines)
  answers[LIVE] = { out = table.concat(lines) }
  return answers
end

--- Runs `fn` with fresh session modules, the fake CLI and the real Snacks
--- windows and terminals.
---@param what    string
---@param answers fun(): table<string, tests.agent.Answer>
---@param fn      fun(a: tests.Attached)
---@param replies? string[] What the confirmations are answered with, in turn
function M.test(what, answers, fn, replies)
  t.test(what, function ()
    for _, name in ipairs({ "agent", "agent.host", "agent.terminals", "agent.recipient", "agent.composer", "agent.review" }) do
      package.loaded[name] = nil
    end
    ---@type tests.Attached
    local a = { cli = fake_agent.install(answers()), agent = require("agent"), pickers = {}, asked = {} }
    h.replace(_G, "Snacks", setmetatable({
      notify = stub.notify,
      notifier = stub.notifier,
      dashboard = function (opts) vim.bo[opts.buf].buftype = "nofile" end,
      picker = { pick = function (opts) table.insert(a.pickers, opts) end }
    }, { __index = real }))
    h.replace(vim.fn, "confirm", function (prompt, buttons)
      table.insert(a.asked, prompt)
      return h.index_of(vim.split(buttons, "\n"), h.must((replies or {})[#a.asked], "asked more than expected: " .. prompt))
    end)
    local ok, err = xpcall(fn, debug.traceback, a)
    vim.cmd.tabfirst()
    vim.cmd("silent! tabonly")
    for _, buf in ipairs(M.terminals()) do vim.api.nvim_buf_delete(buf, { force = true }) end
    h.flush()
    if not ok then error(err, 0) end
  end)
end

---@return integer[] bufs
function M.terminals()
  return vim.tbl_filter(function (buf) return vim.bo[buf].buftype == "terminal" end, vim.api.nvim_list_bufs())
end

---@param buf integer
---@return string? name of the agent whose client runs or ran in `buf`
local function agent_in(buf)
  local terminal = vim.b[buf].snacks_terminal
  return terminal and terminal.cmd[3]:match("^echo ([%w_-]+);")
end

---@param name string
---@return integer? buf
function M.terminal_of(name)
  return vim.iter(M.terminals()):find(function (buf) return agent_in(buf) == name end)
end

--- The agents whose terminal can be seen in `tab`.
---@param tab? integer
---@return string[]
function M.seen(tab)
  local names = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab or 0)) do
    local name = agent_in(vim.api.nvim_win_get_buf(win))
    if name then table.insert(names, name) end
  end
  return names
end

--- Ends the client of `name` with `status`.
---@param name   string
---@param status integer
function M.exit(name, status)
  local buf = h.must(M.terminal_of(name), "no terminal for " .. name)
  vim.api.nvim_chan_send(vim.bo[buf].channel, status .. "\n")
end

---@param name string
---@return boolean
function M.client_runs(name)
  local buf = M.terminal_of(name)
  return buf ~= nil and vim.fn.jobwait({ vim.bo[buf].channel }, 0)[1] == -1
end

--- Picks `name` in the picker opened last.
---@param a    tests.Attached
---@param name string
function M.pick(a, name)
  local picker = h.must(a.pickers[#a.pickers], "no picker is open")
  for _, item in ipairs(picker.items) do
    if item.session and item.session.name == name then
      picker.confirm({ close = function () end }, item)
      h.flush()
      return
    end
  end
  error("the picker doesn't offer " .. name)
end

--- Attaches `name` and waits for its terminal, through the session picker
--- unless the cwd is that agent's own.
---@param a    tests.Attached
---@param name string
function M.attach(a, name)
  local function open() return vim.list_contains(M.seen(), name) and M.client_runs(name) end
  local before, was_open = #a.pickers, open()
  a.agent.open_or_pick()
  M.eventually("nothing opened", function () return #a.pickers > before or not was_open and open() end)
  if #a.pickers > before then M.pick(a, name) end
  M.eventually(name .. " never opened", open)
  h.flush()
end

---@return string[]
function M.messages()
  return vim.tbl_map(function (note) return note.level .. ": " .. note.msg end, h.notified)
end

---@param message string
function M.told(message)
  M.eventually("never said: " .. message .. "\nsaid: " .. vim.inspect(M.messages()), function ()
    return vim.list_contains(M.messages(), message)
  end)
end

return M
