local host = require("agent.host")
local terminals = require("agent.terminals")
local ui = require("agent.ui")
local notify = require("utils.notify").with_title("agent")

--- Decides which agent a message goes to, and sends it.
---@class AgentRecipient
local M = {}

--- The current tab's agent, else the one attached last.
---@return string?
function M.here()
  return terminals.shown_in(vim.api.nvim_get_current_tabpage()) or terminals.last()
end

function M.warn_none()
  notify.warn("no agent to send to. Attach one with <leader>ao or spawn with <leader>an")
end

--- Finds the session whose directory contains `root`, or lets the user pick
--- one when there isn't exactly one.
---@param root     string
---@param on_found fun(name: string) Not called when there is nobody to send to
function M.for_review(root, on_found)
  local origin = ui.here()
  vim.async.run(function ()
    local sessions, why = host.sessions()
    if not sessions then
      notify.error("can't list sessions: " .. why)
      return
    end
    if vim.tbl_isempty(sessions) then
      notify.warn("no sessions running to send the review to")
      return
    end
    if ui.left(origin, "the review", "<leader>ars") then return end
    local live = host.containing(sessions, root)
    if live then
      on_found(live.name)
      return
    end
    notify.warn(("can't tell which session works in %s. Pick who gets the review"):format(root))
    ui.pick_live("send the review to", sessions, nil, function (picked) on_found(picked.name) end)
  end):raise_on_error()
end

--- Says so when the text didn't arrive or may not have.
---@async
---@param name  string
---@param text  string
---@param again string How to send the text again
---@return agent.Outcome
function M.send(name, text, again)
  local outcome, why = host.send(name, text)
  if outcome == "refused" then
    notify.error(("couldn't send to %s: %s"):format(name, why))
  elseif outcome == "unknown" then
    notify.warn(("%s may have got it already. %s.\n%s"):format(name, again, why))
  end
  return outcome
end

return M
