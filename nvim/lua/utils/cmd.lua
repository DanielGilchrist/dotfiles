local notify = require("utils.notify")

local M = {}

---@class utils.cmd.Output
---@field code   integer
---@field stdout string
---@field stderr string

---@class utils.cmd.Opts
---@field progress? string

--- Run a binary without a shell and call back on the main loop when it exits
---@param bin      string
---@param args     string[]
---@param on_exit  fun(output: utils.cmd.Output)
---@param opts?    utils.cmd.Opts
function M.run(bin, args, on_exit, opts)
  local progress = opts and opts.progress
  local progress_id = "utils.cmd." .. bin .. ":" .. (progress or "")

  if progress then
    notify.info(progress, { id = progress_id, timeout = false })
  end

  ---@param result vim.SystemCompleted
  local function finish(result)
    if progress then
      notify.hide(progress_id)
    end
    on_exit({ code = result.code, stdout = result.stdout or "", stderr = result.stderr or "" })
  end

  local started, err = pcall(vim.system, vim.list_extend({ bin }, args), { text = true }, vim.schedule_wrap(finish))

  if not started then
    if progress then
      notify.hide(progress_id)
    end
    local reason = tostring(err):gsub("^[^\n]-:%d+: ", "")
    notify.error(bin .. " couldn't start: " .. reason)
  end
end

--- Show stdout as information and stderr as an error
---@param output utils.cmd.Output
function M.report(output)
  local stdout = vim.trim(output.stdout)
  local stderr = vim.trim(output.stderr)

  if stdout ~= "" then
    notify.info(stdout)
  end

  if stderr ~= "" then
    notify.error(stderr)
  end
end

return M
