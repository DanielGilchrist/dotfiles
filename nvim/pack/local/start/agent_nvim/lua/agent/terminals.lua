local host = require("agent.host")
local is = require("utils.is")
local notify = require("utils.notify").with_title("agent")

--- The terminals attached to agents, and the tab each is in.
---@class AgentTerminals
local M = {}

--- What it takes to open an agent in a terminal.
---@class agent.Attachable
---@field name     string
---@field cwd      string? Nil when unknown
---@field cmd      string[]
---@field unlisted true? Set when no listing just named its session, which may not run

---@class agent.Attached
---@field name   string
---@field cwd    string? Nil when unknown
---@field term   snacks.win
---@field buf    integer
---@field listed boolean Whether a listing had its session just before this client started
---@field since  integer When this client started, in ms
---@field closed integer? The tab its window was last closed in, which it comes back to

--- Agents with a running client, by name.
---@type table<string, agent.Attached?>
local running = {}

--- The buffers of clients that ended with an error, kept so it stays readable
--- until the agent is opened again or its session turns out to be over.
---@type table<string, integer?>
local ended = {}

--- Agents that became ready after the user had moved on, latest last.
---@type agent.Attachable[]
local ready = {}

--- The agent opened or gone to last, while its client runs.
---@type string?
local last

--- A client that ran for this long had a session. The CLI gives a start 10 s
--- and the session's host 5 s to let the client in.
local STARTED_AFTER_MS = 30000

---@param buf integer
---@return integer[] tabs
local function tabs_showing(buf)
  return vim.tbl_map(vim.api.nvim_win_get_tabpage, vim.fn.win_findbuf(buf))
end

--- The tabs an agent is in: where its terminal is shown, else where that was
--- closed.
---@param attached agent.Attached
---@return integer[]
local function tabs_of(attached)
  local tabs = tabs_showing(attached.buf)
  local closed = attached.closed
  if #tabs == 0 and closed and vim.api.nvim_tabpage_is_valid(closed) then return { closed } end
  return tabs
end

---@param tab integer
---@return agent.Attached?
local function attached_in(tab)
  for _, attached in pairs(running) do
    if vim.list_contains(tabs_of(attached), tab) then return attached end
  end
end

--- `t:agent_owner` is the agent a tab was opened for and never changes.
---@param name string
---@return integer? tabid
local function tab_opened_for(name)
  return vim.iter(vim.api.nvim_list_tabpages()):find(function (tab) return vim.t[tab].agent_owner == name end)
end

---@param attached agent.Attached
---@return boolean
local function on_screen(attached)
  return vim.list_contains(tabs_showing(attached.buf), vim.api.nvim_get_current_tabpage())
end

---@param tab integer
---@return boolean
local function only_terminals(tab)
  return vim.iter(vim.api.nvim_tabpage_list_wins(tab)):all(function (win)
    return vim.bo[vim.api.nvim_win_get_buf(win)].buftype == "terminal"
  end)
end

--- Takes the agent off its tab, which goes back to the agent it was opened
--- for while that one runs without a tab.
---@param attached agent.Attached
local function forget(attached)
  running[attached.name] = nil
  if last == attached.name then last = nil end
  for _, tab in ipairs(tabs_of(attached)) do
    local owner = running[vim.t[tab].agent_owner or ""]
    if owner and #tabs_of(owner) == 0 then owner.closed = tab end
  end
end

---@param name string
local function withdraw(name)
  ready = vim.tbl_filter(function (what) return what.name ~= name end, ready)
end

---@param buf integer
local function delete(buf)
  if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
end

---@param name string
local function delete_ended(name)
  local buf = ended[name]
  ended[name] = nil
  if buf then delete(buf) end
end

--- Clears away what is left of an agent whose session ended: its terminal and
--- the tab opened for it, unless that shows another agent by now.
---@param name string
function M.close(name)
  withdraw(name)
  local attached = running[name]
  if attached then forget(attached) end
  local tab = tab_opened_for(name)
  if tab and not attached_in(tab) and #vim.api.nvim_list_tabpages() > 1 then
    pcall(vim.cmd.tabclose, vim.api.nvim_tabpage_get_number(tab))
  end
  if attached then delete(attached.buf) end
  delete_ended(name)
end

--- Tells a client that failed from one that ended with its session, which may
--- have been removed by anyone. Taken for a failure when the CLI can't say, or
--- when the session may never have started, so that no error is lost.
---@async
---@param attached agent.Attached
---@param status   integer
local function settle(attached, status)
  local name, buf = attached.name, attached.buf
  local started = attached.listed or vim.uv.now() - attached.since > STARTED_AFTER_MS
  local sessions = host.sessions()
  if ended[name] ~= buf then return end
  if started and sessions and not sessions[name] then
    M.close(name)
    return
  end
  if #vim.fn.win_findbuf(buf) == 0 then delete_ended(name) end
  notify.warn(("attach %s exited with %d"):format(name, status))
end

local function reload_files()
  local hunks = require("agent.generate.hunks")
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do hunks.reload_changed(buf) end
end

---@param what agent.Attachable
local function run(what)
  local name = what.name
  local term = assert(Snacks.terminal.open(what.cmd, {
    win = {
      position = "right",
      on_win = function (self)
        vim.wo[self.win].winpinned = true
      end
    },
    auto_close = false
  }), "snacks opened no terminal")
  local buf = assert(term.buf, "snacks opened no terminal buffer")
  ---@type agent.Attached
  local attached = { name = name, cwd = what.cwd, term = term, buf = buf, listed = not what.unlisted, since = vim.uv.now() }
  running[name] = attached
  for _, direction in ipairs({ "h", "j", "k", "l" }) do
    vim.keymap.set(
      "t", "<C-" .. direction .. ">", "<C-\\><C-n><C-w>" .. direction,
      { buffer = buf, desc = "agent: go to window " .. direction }
    )
  end
  vim.keymap.set("t", "<C-S-x>", function () require("agent").edit_scrollback() end, {
    buffer = buf,
    desc = "agent: edit scrollback",
    silent = true
  })
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    nested = true,
    callback = reload_files
  })
  vim.api.nvim_create_autocmd("TermClose", {
    buffer = buf,
    once = true,
    callback = function ()
      local status = vim.v.event.status or -1
      vim.schedule(function ()
        if running[name] ~= attached then return end
        if status == 0 then
          M.close(name)
          return
        end
        forget(attached)
        ended[name] = buf
        vim.async.run(settle, attached, status):raise_on_error()
      end)
    end
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function ()
      if running[name] == attached then forget(attached) end
    end
  })
end

local function fill_with_dashboard()
  pcall(function ()
    Snacks.dashboard({
      buf = vim.api.nvim_get_current_buf(),
      win = vim.api.nvim_get_current_win()
    })
  end)
end

--- Goes to the tab opened for the agent, opening it when the agent works
--- somewhere else than the current tab.
---@param name string
---@param cwd  string?
local function enter_own_tab(name, cwd)
  local tab = tab_opened_for(name)
  if tab then
    vim.api.nvim_set_current_tabpage(tab)
    return
  end
  if not cwd or cwd == vim.fn.getcwd() then return end
  vim.cmd("tabnew")
  vim.cmd("tcd " .. vim.fn.fnameescape(cwd))
  vim.t.tabname = name
  vim.t.agent_owner = name
  require("config.tabs").refresh_title()
  fill_with_dashboard()
end

---@param attached agent.Attached
local function hide(attached)
  attached.term:hide()
  for _, win in ipairs(vim.fn.win_findbuf(attached.buf)) do pcall(vim.api.nvim_win_close, win, true) end
end

--- Takes the agent in the current tab off it, for another to take its place.
local function displace()
  local displaced = attached_in(vim.api.nvim_get_current_tabpage())
  if not displaced then return end
  hide(displaced)
  displaced.closed = nil
end

---@param name string
local function opened(name)
  last = name
  withdraw(name)
  vim.schedule(function ()
    vim.cmd("wincmd h")
    vim.cmd("stopinsert")
  end)
end

--- Goes to the tab an agent with a running client is in, or gives it one the
--- way `start` does, and shows its terminal there.
---@param name string
---@return boolean shown false when no client runs
function M.show(name)
  local attached = running[name]
  if not attached then return false end
  local tab = tabs_of(attached)[1]
  if tab then
    vim.api.nvim_set_current_tabpage(tab)
  else
    enter_own_tab(name, attached.cwd)
    displace()
  end
  if on_screen(attached) then
    last = name
    withdraw(name)
  else
    attached.term:show()
    opened(name)
  end
  return true
end

--- Runs a client for the agent in the tab once opened for it, else in this one
--- when its cwd is the current one or unknown, else in a new tab with the
--- dashboard beside it. It takes the place of any agent shown there.
---@param what agent.Attachable One without a running client
function M.start(what)
  enter_own_tab(what.name, what.cwd)
  if ended[what.name] and only_terminals(vim.api.nvim_get_current_tabpage()) then
    vim.cmd("topleft vnew")
    fill_with_dashboard()
  end
  displace()
  run(what)
  delete_ended(what.name)
  opened(what.name)
end

--- Has the next `toggle` open the agent, whose session may be over by then.
---@param what agent.Attachable
function M.offer(what)
  table.insert(ready, { name = what.name, cwd = what.cwd, cmd = what.cmd, unlisted = true })
end

--- Opens the agent that became ready last, if any still waits, which one whose
--- worktree was removed doesn't. Else hides or shows
--- the current tab's agent. Outside an agent tab it goes to the last one.
---@return boolean toggled false when there is no agent to open
function M.toggle()
  ready = vim.tbl_filter(function (what) return not what.cwd or is.directory(what.cwd) end, ready)
  ---@type agent.Attachable?
  local waiting = ready[#ready]
  if waiting then
    if not M.show(waiting.name) then M.start(waiting) end
    return true
  end
  local attached = attached_in(vim.api.nvim_get_current_tabpage())
  if not attached then return last ~= nil and M.show(last) end
  if on_screen(attached) then hide(attached) else attached.term:show() end
  return true
end

--- The agent `tab` is for now, though a toggle may have hidden its terminal.
---@param tab integer
---@return string?
function M.shown_in(tab)
  local attached = attached_in(tab)
  return attached and attached.name
end

--- Whether the error the agent's last client ended with can still be seen.
---@param name string
---@return boolean
function M.shows_failure(name)
  local buf = ended[name]
  return buf ~= nil and #vim.fn.win_findbuf(buf) > 0
end

--- The agent whose terminal can be seen in the current tab.
---@return string?
function M.on_screen()
  local attached = attached_in(vim.api.nvim_get_current_tabpage())
  return attached and on_screen(attached) and attached.name or nil
end

--- The agent opened or gone to last, while it is still attached.
---@return string?
function M.last()
  return last
end

---@param tab integer
local function close_if_only_terminals(tab)
  if not (vim.api.nvim_tabpage_is_valid(tab) and only_terminals(tab)) then return end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    pcall(vim.api.nvim_win_close, win, true)
  end
end

-- An agent tab left with only terminal windows after a `:wq` closes them,
-- which closes the tab, instead of stranding a fullscreen terminal.
vim.api.nvim_create_autocmd("WinClosed", {
  group = vim.api.nvim_create_augroup("agent_nvim_tabs", { clear = true }),
  callback = function (args)
    local win = vim.fn.str2nr(args.match)
    local tab, buf = vim.api.nvim_win_get_tabpage(win), vim.api.nvim_win_get_buf(win)
    local attached = attached_in(tab)
    if not attached then return end
    if attached.buf == buf then attached.closed = tab end
    vim.schedule(function () close_if_only_terminals(tab) end)
  end
})

return M
