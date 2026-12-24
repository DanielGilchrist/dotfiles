local host = require("agent.host")
local ui = require("agent.ui")
local composer = require("agent.composer")
local recipient = require("agent.recipient")
local terminals = require("agent.terminals")
local buf_utils = require("utils.buf")
local is = require("utils.is")
local ui_utils = require("utils.ui")
local notify = require("utils.notify").with_title("agent")

---@class Agent
local M = {}

--- Pre-fills the composer with a `@<path>:<l1>-<l2>` reference to the visual
--- selection, saving the buffer first so the agent reads what it points at.
function M.send_visual()
  local a, b = vim.fn.line("v"), vim.fn.line(".")
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  local path = buf_utils.file_path(0)
  if not path then
    notify.warn("this buffer isn't a file the agent can read")
    return
  end
  if vim.bo.modified then vim.cmd("silent! update") end
  composer.append(("@%s:%d-%d"):format(path, math.min(a, b), math.max(a, b)))
  composer.show()
end

--- Goes through even while the agent asks, which is when a choice is wanted.
---@param n integer
function M.send_choice(n)
  local target = terminals.on_screen()
  if not target then
    notify.warn("no agent is shown in this tab to answer")
    return
  end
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

--- Opens the agent, or when the user has moved on since `origin`, leaves them
--- where they are with <C-.> set to open it.
---@param what   agent.Attachable
---@param origin agent.Origin
local function open(what, origin)
  if ui.still_at(origin) then
    if not terminals.show(what.name) then terminals.start(what) end
    return
  end
  terminals.offer(what)
  notify.info(what.name .. " is ready, <C-.> opens it")
end

---@async
---@param name   string
---@param cwd    string?
---@param origin agent.Origin
---@return boolean attached
local function attach_from(name, cwd, origin)
  if ui.still_at(origin) and terminals.show(name) then return true end
  local argv, why = host.attach_cmd(name)
  if not argv then
    notify.error(("can't attach %s: %s"):format(name, why))
    return false
  end
  open({ name = name, cwd = cwd, cmd = argv }, origin)
  return true
end

--- Jumps to the tab already showing `name`, or attaches the running session.
---@param name string
---@param cwd  string?
local function attach(name, cwd)
  local origin = ui.here()
  vim.async.run(function () attach_from(name, cwd, origin) end):raise_on_error()
end

---@param why string
local function cant_list(why)
  notify.error("can't list sessions: " .. why)
end

--- Whether <leader>ao goes to the session the cwd is inside of. Not when it's
--- the one already shown here, where pressing it again means switching, when
--- its client just failed, or when this Neovim runs in that session.
---@param mine   agent.Session
---@param origin agent.Origin
---@return boolean
local function goes_to(mine, origin)
  return terminals.shown_in(origin.tab) ~= mine.name
    and not terminals.shows_failure(mine.name)
    and mine.name ~= vim.env.AGENT_SESSION
end

--- Attaches the session the cwd is inside of, or offers the picker.
---@async
---@param sessions agent.Sessions
---@param origin   agent.Origin
local function open_or_pick_from(sessions, origin)
  if vim.tbl_isempty(sessions) then
    notify.warn("no sessions running. <leader>an for a worktree agent, <leader>as for a repo session")
    return
  end

  local mine = host.containing(sessions, origin.cwd)
  if mine and goes_to(mine, origin) and attach_from(mine.name, mine.cwd, origin) then return end

  if ui.left(origin, "the session list", "<leader>ao") then return end
  ui.pick_session(sessions, function (pick)
    if pick == "new" then
      M.new_agent()
    else
      attach(pick.name, pick.cwd)
    end
  end)
end

function M.toggle()
  if not terminals.toggle() then M.open_or_pick() end
end

function M.open_or_pick()
  local origin = ui.here()
  vim.async.run(function ()
    local sessions, why = host.sessions()
    if not sessions then return cant_list(why) end
    open_or_pick_from(sessions, origin)
  end):raise_on_error()
end

---@param sub      "attach" | "checkout" | "repo"
---@param args     string[]
---@param on_fail? fun()
local function spawn_headless(sub, args, on_fail)
  local origin = ui.here()
  vim.async.run(function ()
    local prepared, why = host.prepare(sub, args, origin.cwd)
    if not prepared then
      notify.error("agent spawn failed: " .. why)
      if on_fail then on_fail() end
      return
    end
    notify.info("spawned " .. prepared.name .. " (also in the `agent` TUI)")
    open(prepared, origin)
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
      vim.schedule(function () spawn_headless("checkout", { branch }) end)
    end
  })
end

function M.new_agent_no_prompt()
  ui.agent_name("agent name (no prompt)", function (name)
    spawn_headless("attach", { name, "--no-prompt" })
  end)
end

--- The prompt of an agent that couldn't be started, for the next try.
---@type string?
local unsent

function M.new_agent()
  ui.agent_name("agent name", function (name)
    local initial = unsent
    unsent = nil
    ui.new_prompt(function (text)
      spawn_headless("attach", { name, "--prompt=" .. text }, function ()
        unsent = text
        notify.info("the prompt is kept, <leader>an opens it again")
      end)
    end, { initial = initial })
  end)
end

--- The session in the repo's main checkout, named after the repo by `agent
--- repo`, so asking again attaches the same one.
function M.new_repo_session()
  spawn_headless("repo", {})
end

function M.edit_scrollback()
  local name = recipient.here()
  if not name then
    recipient.warn_none()
    return
  end
  local origin = ui.here()
  vim.async.run(function ()
    local lines, why = host.scrollback(name)
    if not lines then
      notify.error(("couldn't read the scrollback of %s: %s"):format(name, why))
      return
    end
    if ui.left(origin, "the scrollback of " .. name, "<leader>ab") then return end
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
    terminals.close(name)
    notify.info(removal.summary)
    if removal.warnings ~= "" then notify.warn(removal.warnings) end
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
  local origin = ui.here()
  vim.async.run(function ()
    local sessions, why = host.sessions()
    if not sessions then return cant_list(why) end
    if vim.tbl_isempty(sessions) then
      notify.warn("no agent sessions to kill")
      return
    end
    if ui.left(origin, "the list of agents to kill", "<leader>ak") then return end
    local mine = host.containing(sessions, origin.cwd)
    local current = terminals.shown_in(origin.tab) or (mine and mine.name)
    ui.pick_live("kill agent", sessions, current, function (live)
      ui_utils.confirm("kill " .. live.name .. " (session, and an agent's worktree and branches)?", function (choice)
        if choice ~= "Ok" then return end
        vim.async.run(tear_down, live.name, "clean"):raise_on_error()
      end)
    end)
  end):raise_on_error()
end

return M
