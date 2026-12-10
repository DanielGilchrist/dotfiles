local notify = require("utils.notify")

---@param text string
---@return string
local function double_quote(text)
  return '"' .. text .. '"'
end

---@return string?
local function maybe_test_name()
  local relative_path = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":.")
  return relative_path:match("test/(.*)_test%.rb$")
end

---@param test_name    string
---@param line_number? integer
---@return string
local function build_test_command(test_name, line_number)
  local test_command = "test " .. double_quote(test_name)

  if line_number then
    test_command = test_command .. ", " .. line_number
  end

  return test_command
end

---@param test_command string
local function save_to_clipboard_and_notify(test_command)
  vim.fn.setreg("+", test_command)
  notify.info(test_command)
end

local function not_a_test_file()
  notify.warn("Not a test file!")
end

---@return integer?
local function find_test_line_number()
  local line_number = vim.fn.search([[\C\v^\s*(test|it)\s]], "bcnW")

  if line_number > 0 then
    return line_number
  end
end

local function yank_test_line()
  local test_name = maybe_test_name()

  if test_name then
    local test_command = build_test_command(test_name)
    save_to_clipboard_and_notify(test_command)
  else
    not_a_test_file()
  end
end

local function yank_test_line_with_number()
  local test_name = maybe_test_name()

  if test_name then
    local line_number = find_test_line_number()

    if line_number then
      local test_command = build_test_command(test_name, line_number)
      save_to_clipboard_and_notify(test_command)
    else
      notify.warn("Unable to find test line number. Move the cursor inside a test and try again.")
    end
  else
    not_a_test_file()
  end
end

return { yank = yank_test_line, yank_with_number = yank_test_line_with_number }
