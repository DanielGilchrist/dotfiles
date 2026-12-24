local t = require("t")
local h = require("helpers")

local A = { "local a = 1", "return a" }
local B = { "local b = 1", "print('hi')", "return b" }
local GREET = "@@ replace lines 2-2 of b.lua # greet\nprint('hello')\n"

---@return integer? win
local function float()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.fn.win_gettype(win) == "popup" then return win end
  end
end

---@param win integer
---@return string
local function title(win)
  local out = ""
  for _, chunk in ipairs(vim.api.nvim_win_get_config(win).title or {}) do out = out .. chunk[1] end
  return out
end

---@param key string
local function press(key)
  vim.api.nvim_feedkeys(vim.keycode(key), "xt", false)
  h.flush()
end

---@return integer a, integer b
local function edit_other_file()
  h.file("b.lua", B)
  local a = h.open("a.lua", A)
  h.run("generate", "greet", GREET)
  return a, vim.fn.bufnr("b.lua")
end

t.test("a reply into another file shows it in a float that stays after the run", function ()
  local a, b = edit_other_file()
  local win = h.must(float(), "no float is open")
  t.eq({ vim.api.nvim_win_get_buf(win), vim.api.nvim_win_get_cursor(win)[1] }, { b, 2 })
  t.eq(title(win), " ✓ b.lua:2 · <CR> jump · q close ")
  t.eq(vim.api.nvim_get_current_buf(), a)
end)

t.test("any key closes the float and still does what it does", function ()
  local a = edit_other_file()
  h.cursor(1)
  press("j")
  t.eq(float(), nil, "the float is still open")
  t.eq({ vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1] }, { a, 2 })
end)

t.test("<CR> closes the float and jumps to the edit", function ()
  local _, b = edit_other_file()
  local win = vim.api.nvim_get_current_win()
  press("<CR>")
  t.eq(float(), nil, "the float is still open")
  t.eq({ vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf(), vim.api.nvim_win_get_cursor(0)[1] }, { win, b, 2 })
end)
