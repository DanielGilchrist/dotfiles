---@type table<string, string>
local commands = {
  ClockIn = "clock_in",
  ClockBreakStart = "clock_break_start",
  ClockBreakFinish = "clock_break_finish",
  ClockOut = "clock_out",
  TimeWorked = "time_worked",
  TimeWorkedDisplay = "time_worked_display"
}

for command, name in pairs(commands) do
  vim.api.nvim_create_user_command(command, function ()
    require("tanda_cli")[name]()
  end, {})
end
