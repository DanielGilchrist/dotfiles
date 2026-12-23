local host = require("agent.host")
local ui = require("agent.ui")
local composer = require("agent.composer")
local file = require("utils.file")
local is = require("utils.is")
local ui_utils = require("utils.ui")
local notify = require("utils.notify").with_title("agent")

---@class Agent
local M = {}

---@type table<string, snacks.win?>
local terminals = {}

---@type string?
local last_attached

--- `t:agent_owner` is the agent a tab was opened for and never changes.
--- `t:agent_shown` is the agent whose terminal the tab shows now.
---@param tab integer
---@return string?
local function shown_in(tab)
  return vim.t[tab].agent_shown
end

---@param name string
---@return integer? tabid
local function tab_for_agent(name)
  return vim.iter(vim.api.nvim_list_tabpages()):find(function (tab) return shown_in(tab) == name end)
end

--- The only writer of `t:agent_shown`, so no two tabs claim one agent.
---@param tab  integer
---@param name string?
local function show_in(tab, name)
  local claimed = name and tab_for_agent(name)
  if claimed and claimed ~= tab then vim.t[claimed].agent_shown = nil end
  vim.t[tab].agent_shown = name
end

--- Where an attach was asked from, read before anything is awaited.
---@class agent.Origin
---@field tab   integer
---@field cwd   string
---@field shown string?

---@return agent.Origin
local function here()
  local tab = vim.api.nvim_get_current_tabpage()
  return { tab = tab, cwd = vim.fn.getcwd(), shown = shown_in(tab) }
end

---@return string?
local function current_agent()
  return shown_in(vim.api.nvim_get_current_tabpage())
end

---@return string?
local function require_target()
  local target = current_agent() or last_attached
  if not target then
    notify.warn("no agent to send to. Attach one with <leader>ao or spawn with <leader>an")
  end
  return target
end

---@async
---@param text string
---@return boolean sent
function M.send_text(text)
  local target = require_target()
  if not target then return false end
  local ok, why = host.send(target, text)
  if not ok then notify.error("couldn't send to " .. target .. ": " .. why) end
  return ok
end

--- Pre-fills the composer with a `@<path>:<l1>-<l2>` reference to the visual
--- selection, saving the buffer first so the agent reads what it points at.
function M.send_visual()
  local a, b = vim.fn.line("v"), vim.fn.line(".")
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  local path = vim.api.nvim_buf_get_name(0)
  if is.empty(path) then
    notify.warn("buffer has no file path")
    return
  end
  if vim.bo.modified then vim.cmd("silent! update") end
  composer.append(("@%s:%d-%d"):format(path, math.min(a, b), math.max(a, b)))
  composer.show()
end

--- Goes through even while the agent asks, which is when a choice is wanted.
---@param n integer
function M.send_choice(n)
  local target = require_target()
  if not target then return end
  vim.async.run(function ()
    local ok, why = host.choose(target, n)
    if not ok then notify.error("couldn't answer " .. target .. ": " .. why) end
  end):raise_on_error()
end

--- Asks wezterm to open dev-server tabs for the cwd in a region it picks.
function M.spawn_dev()
  local cwd = vim.fn.getcwd()
  if not is.executable(cwd .. "/bin/dev") then
    notify.warn("spawn-dev: no bin/dev in " .. cwd)
    return
  end
  vim.ui.select({ "us", "eu", "apac" }, { prompt = "Region for dev tabs:" }, function (region)
    if not region then return end
    local b64 = vim.base64.encode(region .. "|" .. cwd)
    local osc = ("\27]1337;SetUserVar=agent-spawn-dev=%s\7"):format(b64)
    local ok, err = pcall(vim.api.nvim_chan_send, vim.v.stderr, osc)
    if ok then
      notify.info("spawn-dev: sent region=" .. region)
    else
      notify.error("spawn-dev: write to stderr failed: " .. err)
    end
  end)
end

--- Stops showing `name` anywhere, handing a tab back to the agent it was
--- opened for while that one's terminal lives. With `close_tab`, closes the
--- tab opened for `name` unless the tab shows another agent by now.
---@param name      string
---@param close_tab boolean
local function release(name, close_tab)
  local tabs = vim.api.nvim_list_tabpages()
  for _, tab in ipairs(tabs) do
    local shown = shown_in(tab)
    local owner = vim.t[tab].agent_owner
    if shown == name then
      local back = owner ~= name and terminals[owner] and not tab_for_agent(owner)
      show_in(tab, back and owner or nil)
    end
    if close_tab and owner == name and (shown == nil or shown == name) and #tabs > 1 then
      pcall(vim.cmd.tabclose, vim.api.nvim_tabpage_get_number(tab))
    end
  end
  if last_attached == name then last_attached = nil end
end

--- A failed attach keeps its buffer so the error stays readable.
---@param name   string
---@param buf    integer
---@param status integer
local function forget_terminal(name, buf, status)
  release(name, status == 0)
  if status ~= 0 then
    notify.warn(("attach %s exited with %d"):format(name, status))
    return
  end
  if vim.api.nvim_buf_is_valid(buf) then pcall(vim.api.nvim_buf_delete, buf, { force = true }) end
end

---@param name string
---@param cmd  string[]
local function open_agent_terminal(name, cmd)
  local term = Snacks.terminal.open(cmd, {
    win = {
      position = "right",
      on_win = function (self)
        vim.wo[self.win].winpinned = true
      end
    },
    auto_close = false
  })
  local buf = assert(term and term.buf, "snacks opened no terminal buffer")
  terminals[name] = term
  local function drop()
    if terminals[name] == term then terminals[name] = nil end
  end
  for _, direction in ipairs({ "h", "j", "k", "l" }) do
    vim.keymap.set(
      "t", "<C-" .. direction .. ">", "<C-\\><C-n><C-w>" .. direction,
      { buffer = buf, desc = "agent: go to window " .. direction }
    )
  end
  vim.api.nvim_create_autocmd("TermClose", {
    buffer = buf,
    once = true,
    callback = function ()
      drop()
      local status = vim.v.event.status or -1
      vim.schedule(function () forget_terminal(name, buf, status) end)
    end
  })
  vim.api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = drop })
end

---@param term snacks.win
---@return boolean
local function in_current_tab(term)
  local win = term.win
  return win ~= nil and vim.api.nvim_win_is_valid(win)
    and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
end

--- Moves the terminal into the current tab, closing its window elsewhere.
---@param term snacks.win
local function show_here(term)
  if in_current_tab(term) then return end
  term:hide()
  term:show()
end

---@param name string
---@param cmd  string[]
local function reveal_terminal(name, cmd)
  local term = terminals[name]
  if term then
    show_here(term)
  else
    open_agent_terminal(name, cmd)
  end
  vim.schedule(function ()
    vim.cmd("wincmd h")
    vim.cmd("stopinsert")
  end)
end

---@param name string
---@return boolean focused
local function focus_tab_of(name)
  local tab = tab_for_agent(name)
  if not tab then return false end
  vim.api.nvim_set_current_tabpage(tab)
  last_attached = name
  return true
end

--- An agent whose cwd is the origin's, or that has none, is split into the
--- origin tab. Any other gets a tab of its own with the dashboard beside it.
---@param name   string
---@param cwd    string?
---@param cmd    string[]
---@param origin agent.Origin
local function open_agent(name, cwd, cmd, origin)
  if not cwd or cwd == origin.cwd then
    if not vim.api.nvim_tabpage_is_valid(origin.tab) then
      notify.warn(("didn't attach %s: the tab it was asked from is gone"):format(name))
      return
    end
    vim.api.nvim_set_current_tabpage(origin.tab)
  else
    vim.cmd("tabnew")
    vim.cmd("tcd " .. vim.fn.fnameescape(cwd))
    vim.t.tabname = name
    vim.t.agent_owner = name
    require("config.tabs").refresh_title()
    pcall(function ()
      Snacks.dashboard({
        buf = vim.api.nvim_get_current_buf(),
        win = vim.api.nvim_get_current_win()
      })
    end)
  end
  show_in(vim.api.nvim_get_current_tabpage(), name)
  last_attached = name
  reveal_terminal(name, cmd)
end

---@async
---@param name   string
---@param cwd    string?
---@param origin agent.Origin
local function attach_from(name, cwd, origin)
  if focus_tab_of(name) then return end
  local argv, why = host.attach_cmd(name)
  if not argv then
    notify.error(("can't attach %s: %s"):format(name, why))
    return
  end
  if focus_tab_of(name) then return end
  open_agent(name, cwd, argv, origin)
end

--- Jumps to the tab already showing `name`, or attaches the running session.
---@param name string
---@param cwd  string?
local function attach(name, cwd)
  local origin = here()
  vim.async.run(function () attach_from(name, cwd, origin) end):raise_on_error()
end

---@param why string
local function cant_list(why)
  notify.error("can't list sessions: " .. why)
end

--- Attaches the session the cwd is inside of. Offers the picker when there is
--- none, when it's the one already shown here, where pressing <leader>ao again
--- means switching, and when the cwd is that session's own.
---@async
---@param sessions agent.Sessions
---@param origin   agent.Origin
local function open_or_pick_from(sessions, origin)
  if vim.tbl_isempty(sessions) then
    notify.warn("no sessions running. <leader>an for a worktree agent, <leader>as for a repo session")
    return
  end

  local mine = host.containing(sessions, origin.cwd)
  if mine and origin.shown ~= mine.name and origin.cwd ~= mine.cwd then
    attach_from(mine.name, mine.cwd, origin)
    return
  end

  ui.pick_session(sessions, function (pick)
    if pick == "new" then
      M.new_agent()
    else
      attach(pick.name, pick.cwd)
    end
  end)
end

--- Hides or shows the current tab's agent terminal. Outside an agent tab it
--- goes to the last attached agent, or the picker.
function M.toggle()
  local shown = current_agent()
  local term = shown and terminals[shown]
  if term then
    if in_current_tab(term) then term:hide() else show_here(term) end
    return
  end

  local last = last_attached
  if last and focus_tab_of(last) then return end
  local origin = here()
  vim.async.run(function ()
    local sessions, why = host.sessions()
    if not sessions then return cant_list(why) end
    local live = last and sessions[last]
    if live then
      attach_from(live.name, live.cwd, origin)
    else
      open_or_pick_from(sessions, origin)
    end
  end):raise_on_error()
end

function M.open_or_pick()
  local origin = here()
  vim.async.run(function ()
    local sessions, why = host.sessions()
    if not sessions then return cant_list(why) end
    open_or_pick_from(sessions, origin)
  end):raise_on_error()
end

---@param sub  "attach" | "checkout" | "repo"
---@param args string[]
local function spawn_headless(sub, args)
  local origin = here()
  vim.async.run(function ()
    local prepared, why = host.prepare(sub, args, origin.cwd)
    if not prepared then
      notify.error("agent spawn failed: " .. why)
      return
    end
    notify.info("spawned " .. prepared.name .. " (also in the `agent` TUI)")
    if focus_tab_of(prepared.name) then return end
    open_agent(prepared.name, prepared.cwd, prepared.cmd, origin)
  end):raise_on_error()
end

--- Attaches the worktree of a picked branch, creating it with a bare agent
--- when there is none.
function M.checkout_agent()
  Snacks.picker.git_branches({
    all = true,
    confirm = function (picker, item)
      picker:close()
      if not (item and item.branch) then return end
      local branch = (item.branch:gsub("^remotes/", ""):gsub("^origin/", ""))
      spawn_headless("checkout", { branch })
    end
  })
end

function M.new_agent_no_prompt()
  ui.agent_name("agent name (no prompt)", function (name)
    spawn_headless("attach", { name, "--no-prompt" })
  end)
end

function M.new_agent()
  ui.agent_name("agent name", function (name)
    ui.new_prompt(function (text)
      local tmp = vim.fn.tempname() .. ".md"
      if not file.write(tmp, text) then
        notify.error("could not write seed file")
        return
      end
      spawn_headless("attach", { name, "--seed", tmp })
    end)
  end)
end

--- The session in the repo's main checkout, named after the repo by `agent
--- repo`, so asking again attaches the same one.
function M.new_repo_session()
  spawn_headless("repo", {})
end

function M.edit_scrollback()
  local name = require_target()
  if not name then return end
  vim.async.run(function ()
    local lines, why = host.scrollback(name)
    if not lines then
      notify.error(("couldn't read the scrollback of %s: %s"):format(name, why))
      return
    end
    local title = ("agent-scrollback://%s"):format(name)
    local stale = vim.fn.bufnr(title)
    if stale ~= -1 then pcall(vim.api.nvim_buf_delete, stale, { force = true }) end
    vim.cmd("tabnew")
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_buf_set_name(buf, title)
    vim.cmd("normal! G")
  end):raise_on_error()
end

local DISCARD = "Discard &!"

--- Only `!` in answer to what the CLI says would be lost discards it. Every
--- other key keeps the agent or is ignored.
---@async
---@param name    string
---@param consent agent.Consent
local function tear_down(name, consent)
  local removal = host.remove(name, consent)
  if removal.kind == "removed" then
    notify.info(removal.summary)
    if removal.warnings ~= "" then notify.warn(removal.warnings) end
    release(name, true)
  elseif removal.kind == "failed" then
    notify.error("kill failed: " .. removal.why)
  else
    ui_utils.choice({ "&Cancel", DISCARD }, { prompt = removal.why, default = 1, type = "Warning" }, function (choice)
      if choice ~= DISCARD then return end
      vim.async.run(tear_down, name, "discard"):raise_on_error()
    end)
  end
end

function M.kill_agent()
  local origin = here()
  vim.async.run(function ()
    local sessions, why = host.sessions()
    if not sessions then return cant_list(why) end
    if vim.tbl_isempty(sessions) then
      notify.warn("no agent sessions to kill")
      return
    end
    local mine = host.containing(sessions, origin.cwd)
    ui.pick_kill(sessions, origin.shown or (mine and mine.name), function (live)
      ui_utils.confirm("kill " .. live.name .. " (session, and an agent's worktree and branches)?", function (choice)
        if choice ~= "Ok" then return end
        vim.async.run(tear_down, live.name, "clean"):raise_on_error()
      end)
    end)
  end):raise_on_error()
end

local agent_augroup = vim.api.nvim_create_augroup("agent_nvim_tabs", { clear = true })

-- An agent tab left with only terminal windows after a `:wq` closes them,
-- which closes the tab, instead of stranding a fullscreen terminal.
vim.api.nvim_create_autocmd("WinClosed", {
  group = agent_augroup,
  callback = function (args)
    local closing = vim.fn.str2nr(args.match)
    local tab = vim.api.nvim_win_get_tabpage(closing)
    if not shown_in(tab) then return end
    vim.schedule(function ()
      if not vim.api.nvim_tabpage_is_valid(tab) then return end
      local wins = vim.api.nvim_tabpage_list_wins(tab)
      for _, win in ipairs(wins) do
        if vim.bo[vim.api.nvim_win_get_buf(win)].buftype ~= "terminal" then return end
      end
      for _, win in ipairs(wins) do
        pcall(vim.api.nvim_win_close, win, true)
      end
    end)
  end
})

return M
