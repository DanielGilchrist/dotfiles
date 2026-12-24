local ui = require("agent.ui")

--- Shows what is about to be sent, a page at a time.
---@class AgentReviewPreview
local M = {}

---@param pages   string[]
---@param to      string
---@param on_send fun() Called once the float is closed
function M.open(pages, to, on_send)
  local total = #pages

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].bufhidden = "wipe"

  local width = math.floor(vim.o.columns * 0.7)
  local height = math.floor(vim.o.lines * 0.6)
  ---@param title string
  ---@return vim.api.keyset.win_config
  local function float_cfg(title)
    return {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((vim.o.lines - height) / 2),
      col = math.floor((vim.o.columns - width) / 2),
      style = "minimal",
      border = "rounded",
      title = title,
      title_pos = "center"
    }
  end

  local idx = 1
  ---@type integer | nil
  local win = vim.api.nvim_open_win(buf, true, float_cfg(""))
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].breakindent = true

  local function show_page()
    local page = assert(pages[idx], "review page out of range")
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(page, "\n", { plain = true }))
    vim.bo[buf].modifiable = false
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(
        vim.api.nvim_win_set_config, win,
        float_cfg((" review %d/%d: ]/[ nav, <C-s> send all to %s, %s "):format(idx, total, to, ui.CANCEL_HINT))
      )
      pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
    end
  end

  local function close_preview()
    if win and vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
    win = nil
  end
  local function send()
    close_preview()
    on_send()
  end
  ---@param delta integer
  local function nav(delta)
    idx = ((idx - 1 + delta) % total) + 1
    show_page()
  end

  local kopts = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set("n", "]", function () nav(1) end, kopts)
  vim.keymap.set("n", "[", function () nav(-1) end, kopts)
  vim.keymap.set("n", "<Tab>", function () nav(1) end, kopts)
  vim.keymap.set("n", "<S-Tab>", function () nav(-1) end, kopts)
  vim.keymap.set("n", "<C-s>", send, kopts)
  ui.map_cancel(buf, close_preview)
  vim.keymap.set("n", "<Esc>", close_preview, kopts)

  show_page()
end

return M
