local cmd = require("utils.cmd")

---@param output utils.cmd.Output
local function show_window(output)
  local text = vim.trim(output.stdout .. output.stderr)

  if text == "" then
    return
  end

  Snacks.win({
    title = "Time worked for the week",
    text = vim.split(text, "\n"),
    width = 0.4,
    border = "rounded",
    bo = {
      modifiable = false,
      readonly = true
    }
  })
end

---@class TandaCommand
---@field args     string[]
---@field on_exit? fun(output: utils.cmd.Output)

---@type table<string, TandaCommand>
local commands = {
  clock_in = { args = { "clockin", "start" } },
  clock_break_start = { args = { "clockin", "break", "start" } },
  clock_break_finish = { args = { "clockin", "break", "finish" } },
  clock_out = { args = { "clockin", "finish" } },
  time_worked = { args = { "time_worked", "week" } },
  time_worked_display = { args = { "time_worked", "week", "--display" }, on_exit = show_window }
}

---@type table<string, fun()>
local M = {}

for name, command in pairs(commands) do
  M[name] = function ()
    cmd.run("tanda_cli", vim.list_extend(vim.deepcopy(command.args), { "--no-colour" }), command.on_exit or cmd.report)
  end
end

return M
