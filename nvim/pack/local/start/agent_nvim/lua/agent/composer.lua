local recipient = require("agent.recipient")
local ui = require("agent.ui")
local buf_utils = require("utils.buf")
local is = require("utils.is")
local notify = require("utils.notify").with_title("agent")

--- Bottom-split prompt buffer that keeps its text while hidden.
---@class AgentComposer
local M = {}

---@class agent.Composer
---@field buf      integer
---@field to?      string The agent its window names, and the one that gets the text
---@field entered  boolean Whether the cursor is in it, which it isn't when `:wa` elsewhere writes it
---@field sending? vim.async.Task<agent.Outcome ...>
---@field kept?    integer The changedtick of the text last said to be kept

---@type agent.Composer?
local composer

---@param c agent.Composer
---@return boolean
local function sending(c)
  return c.sending ~= nil and not c.sending:completed()
end

---@param buf integer
local function hide(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    pcall(vim.api.nvim_win_close, win, true)
  end
end

---@param buf integer
local function clear(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  vim.bo[buf].modified = false
end

--- Settles who gets the text and names them above it. Left alone while a text
--- is on its way to somebody.
---@param c agent.Composer
local function address(c)
  if sending(c) then return end
  c.to = recipient.here()
  local bar = c.to and (" prompt to %s: <C-s>/:wq submit, q/<Esc><Esc> cancel "):format(c.to)
    or " no agent to send to: <leader>ao attaches one, q/<Esc><Esc> cancel "
  for _, win in ipairs(vim.fn.win_findbuf(c.buf)) do vim.wo[win].winbar = bar end
end

---@param c agent.Composer
local function cancel(c)
  if not sending(c) then clear(c.buf) end
  hide(c.buf)
end

--- The buffer is locked while the text is in flight. Should it be unlocked
--- meanwhile, whatever was typed is kept instead of cleared.
---@param c     agent.Composer
---@param close boolean
local function submit(c, close)
  if sending(c) then return end
  local buf = c.buf
  local text = vim.trim(buf_utils.text(buf))
  if is.empty(text) then
    if close then cancel(c) end
    return
  end
  local to = c.to
  if not to then
    recipient.warn_none()
    return
  end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local task = vim.async.run(function ()
    vim.bo[buf].modifiable = false
    return recipient.send(to, text, "The text is kept, <C-s> sends it again")
  end)
  c.sending = task
  task:on_complete(function (err, outcome)
    local alive = vim.api.nvim_buf_is_valid(buf)
    if alive then vim.bo[buf].modifiable = true end
    if err ~= nil then error(task:traceback(err), 0) end
    if not alive then return end
    if outcome ~= "sent" then
      vim.bo[buf].modified = true
      return
    end
    if vim.api.nvim_buf_get_changedtick(buf) ~= tick then
      notify.info("sent. What was typed while sending is kept")
      return
    end
    clear(buf)
    if close then hide(buf) end
  end)
end

---@return agent.Composer
local function ensure()
  if composer and vim.api.nvim_buf_is_valid(composer.buf) then return composer end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  pcall(vim.api.nvim_buf_set_name, buf, "agent-composer")
  ---@type agent.Composer
  local c = { buf = buf, entered = false }
  composer = c

  vim.keymap.set("n", "<C-s>", function () submit(c, true) end, { buffer = buf, silent = true, desc = "agent: submit" })
  vim.keymap.set("i", "<C-s>", "<Esc><C-s>", { buffer = buf, silent = true, remap = true, desc = "agent: submit" })
  vim.keymap.set("n", "q", function () cancel(c) end, { buffer = buf, silent = true, desc = "agent: cancel" })
  vim.keymap.set("n", "<Esc><Esc>", function () cancel(c) end, { buffer = buf, silent = true, desc = "agent: cancel" })

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function ()
      if not (c.entered or sending(c)) and is.not_empty(vim.trim(buf_utils.text(buf))) then
        local tick = vim.api.nvim_buf_get_changedtick(buf)
        if c.kept == tick then return end
        c.kept = tick
        notify.info("the prompt you were writing isn't sent, and :wqa won't quit while it's there. <leader>ap opens it, then <C-s> sends or q discards it")
        return
      end
      vim.bo[buf].modified = false
      submit(c, false)
    end
  })

  vim.api.nvim_create_autocmd("QuitPre", {
    group = vim.api.nvim_create_augroup("agent_nvim_composer", { clear = true }),
    desc = "Has a :wqa that the text stops say so again",
    callback = function () c.kept = nil end
  })

  vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, {
    buffer = buf,
    callback = function ()
      c.entered = true
      address(c)
    end
  })

  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    buffer = buf,
    callback = function () c.entered = false end
  })

  return c
end

--- Focuses the composer window of the current tab, or opens one here and
--- closes those in other tabs.
function M.show()
  local c = ensure()
  local buf = c.buf
  local tab = vim.api.nvim_get_current_tabpage()
  ---@type integer?
  local here
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_get_tabpage(win) == tab then
      here = here or win
    else
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  if here then
    vim.api.nvim_set_current_win(here)
    address(c)
    return
  end
  local win = ui.prompt_split(buf)
  vim.api.nvim_win_set_cursor(win, { vim.api.nvim_buf_line_count(buf), 0 })
end

---@param text string
function M.append(text)
  local c = ensure()
  local buf = c.buf
  if sending(c) then
    notify.warn("the composer is still sending. Try again once it's done")
    return
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local has_content = is.not_empty(vim.trim(table.concat(lines, "")))
  local added = vim.split(text, "\n", { plain = true })
  if has_content then
    table.insert(lines, "")
    vim.list_extend(lines, added)
  else
    lines = added
  end
  table.insert(lines, "")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
end

return M
