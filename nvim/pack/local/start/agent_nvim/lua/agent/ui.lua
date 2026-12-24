local buf_utils = require("utils.buf")
local is = require("utils.is")
local ui_utils = require("utils.ui")
local notify = require("utils.notify").with_title("agent")

---@class AgentUI
local M = {}

--- Where something was asked from, read before anything is awaited.
---@class agent.Origin
---@field tab integer
---@field win integer
---@field cwd string

---@return agent.Origin
function M.here()
  return {
    tab = vim.api.nvim_get_current_tabpage(),
    win = vim.api.nvim_get_current_win(),
    cwd = vim.fn.getcwd()
  }
end

---@param origin agent.Origin
---@return boolean
function M.still_at(origin)
  return vim.api.nvim_get_current_win() == origin.win
end

--- Whether the user has moved on since `origin`, in which case it says that
--- `what` wasn't opened and which key does.
---@param origin agent.Origin
---@param what   string
---@param key    string
---@return boolean
function M.left(origin, what, key)
  if M.still_at(origin) then return false end
  notify.info(("didn't open %s, since you moved on. %s asks again"):format(what, key))
  return true
end

local NAME_MAX = 48
local NAME_RULE = "must start with a letter or digit and contain only letters, digits, '.', '-' or '_'"

---@param name string
---@return string | nil problem
local function name_problem(name)
  if name == "" then return nil end
  if #name > NAME_MAX then return "too long (" .. #name .. "/" .. NAME_MAX .. ")" end
  if not name:match("^%w[%w._-]*$") then return NAME_RULE end
  return nil
end

--- Single-line agent-name input with the limit enforced as you type: the
--- title shows the count, the overflow and bad characters are highlighted,
--- and confirming an invalid name re-opens the input with the text kept.
---@param prompt     string
---@param on_confirm fun(name: string)
---@param default?   string
function M.agent_name(prompt, on_confirm, default)
  ---@param name string
  ---@return string[][]
  local function title_for(name)
    local problem = name_problem(name)
    local hl = problem and "DiagnosticError" or "SnacksInputTitle"
    return {
      { " " .. prompt .. " ", "SnacksInputTitle" }, { problem or (#name .. "/" .. NAME_MAX), hl },
      { " ", "SnacksInputTitle" }
    }
  end

  local win
  win = Snacks.input({
    prompt = prompt,
    default = default,
    prompt_pos = false,
    icon_pos = "left",
    win = { title = title_for(default or ""), title_pos = "center" },
    highlight = function (text)
      local marks = {}
      if #text > NAME_MAX then table.insert(marks, { NAME_MAX, #text, "DiagnosticUnderlineError" }) end
      for start, stop in text:gmatch("()[^%w._-]+()") do
        table.insert(marks, { start - 1, stop - 1, "DiagnosticUnderlineError" })
      end
      if text:match("^[._-]") then table.insert(marks, { 0, 1, "DiagnosticUnderlineError" }) end
      return marks
    end
  },
    function (value)
      local name = value and vim.trim(value) or ""
      if name == "" then return end
      local problem = name_problem(name)
      if problem then
        notify.warn("agent name " .. problem)
        M.agent_name(prompt, on_confirm, name)
        return
      end
      on_confirm(name)
    end)

  win:on({ "TextChangedI", "TextChanged" }, function ()
    if not win:valid() then return end
    win.opts.title = title_for(vim.trim(win:text()))
    win:update()
  end, { buf = true }
  )
end

--- Shows `buf` in the window for writing a prompt, below everything else.
---@param buf integer
---@return integer win
function M.prompt_split(buf)
  vim.cmd("botright 10split")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  return win
end

M.CANCEL_HINT = "q/<C-c> cancel"

--- The keys that cancel a prompt, the same in every one.
---@param buf    integer
---@param cancel fun()
function M.map_cancel(buf, cancel)
  local opts = { buffer = buf, nowait = true, silent = true, desc = "agent: cancel" }
  for _, lhs in ipairs({ "q", "<Esc><Esc>", "<C-c>" }) do vim.keymap.set("n", lhs, cancel, opts) end
  vim.keymap.set("i", "<C-c>", "<C-g>u<Esc><C-c>", vim.tbl_extend("force", opts, { remap = true }))
end

---@class agent.PromptOpts
---@field title?       string
---@field initial?     string
---@field split?       boolean Below everything else, instead of floating
---@field allow_empty? boolean Whether an empty text is submitted, instead of only closing the prompt
---@field on_close?    fun() Runs once, however the prompt closes, before a text is submitted

---@param on_submit fun(text: string) Gets the text without the space around it
---@param opts?     agent.PromptOpts
function M.new_prompt(on_submit, opts)
  opts = opts or {}
  local title = opts.title or (" new agent prompt: <C-s> submit, %s "):format(M.CANCEL_HINT)

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  if is.not_empty(opts.initial) then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, opts.initial)
  end
  local on_close = opts.on_close
  if on_close then
    vim.api.nvim_buf_attach(buf, false, { on_detach = function () on_close() end })
  end

  local function close() vim.api.nvim_buf_delete(buf, { force = true }) end

  local function submit()
    local text = vim.trim(buf_utils.text(buf))
    close()
    if opts.allow_empty or is.not_empty(text) then on_submit(text) end
  end

  if opts.split then
    vim.wo[M.prompt_split(buf)].winbar = ui_utils.escape_format(title)
  else
    Snacks.win({
      buf = buf,
      title = title,
      width = 0.7,
      height = 0.5,
      border = "rounded",
      wo = { wrap = true, linebreak = true, breakindent = true }
    })
  end

  local map_opts = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set("n", "<C-s>", submit, map_opts)
  M.map_cancel(buf, close)
  local remap_opts = { buffer = buf, nowait = true, silent = true, remap = true }
  vim.keymap.set("i", "<C-s>", "<Esc><C-s>", remap_opts)
  vim.cmd("startinsert")
end

local NEW_AGENT_LABEL = "✦ new agent (this worktree)"

---@class agent.PickItem: snacks.picker.finder.Item
---@field text     string
---@field session? agent.Session Nil for the new-agent row

---@class agent.SessionItem: agent.PickItem
---@field session agent.Session

---@generic T: agent.PickItem
---@param title   string
---@param items   T[]
---@param on_pick fun(item: T)
local function pick_with_preview(title, items, on_pick)
  Snacks.picker.pick({
    source = "agent_sessions",
    title = title,
    items = items,
    format = function (item) return { { item.text } } end,
    preview = function (ctx)
      local live = ctx.item.session
      if not live then
        ctx.preview:set_title(ctx.item.text)
        ctx.preview:set_lines({})
        return
      end
      ctx.preview:set_title(live.name)
      Snacks.picker.preview.cmd({ "agent", "dump", live.name }, ctx)
    end,
    confirm = function (picker, item)
      picker:close()
      if item then vim.schedule(function () on_pick(item) end) end
    end
  })
end

--- Sorted by name, with `current` first and marked.
---@param sessions agent.Sessions
---@param current? string
---@return agent.SessionItem[]
local function session_items(sessions, current)
  local names = vim.tbl_keys(sessions)
  table.sort(names, function (a, b)
    if (a == current) ~= (b == current) then return a == current end
    return a < b
  end)
  return vim.tbl_map(function (name)
    return { text = name == current and ("(current) " .. name) or name, session = sessions[name] }
  end, names)
end

---@param sessions agent.Sessions
---@param on_pick  fun(pick: agent.Session | "new")
function M.pick_session(sessions, on_pick)
  ---@type agent.PickItem[]
  local items = { { text = NEW_AGENT_LABEL } }
  vim.list_extend(items, session_items(sessions))
  pick_with_preview("agent session", items, function (item) on_pick(item.session or "new") end)
end

---@param title    string
---@param sessions agent.Sessions
---@param current  string?
---@param on_pick  fun(live: agent.Session)
function M.pick_live(title, sessions, current, on_pick)
  pick_with_preview(title, session_items(sessions, current), function (item) on_pick(item.session) end)
end

return M
