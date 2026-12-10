if vim.g.loaded_agent_nvim then return end
vim.g.loaded_agent_nvim = true

require("agent.keymaps").register()

vim.api.nvim_create_user_command("AgentNew", function () require("agent").new_agent() end, {})
vim.api.nvim_create_user_command("AgentNewSession", function () require("agent").new_repo_session() end, {})
vim.api.nvim_create_user_command("AgentOpen", function () require("agent").open_or_pick() end, {})
vim.api.nvim_create_user_command("AgentPrompt", function () require("agent.composer").show() end, {})
vim.api.nvim_create_user_command("AgentKill", function () require("agent").kill_agent() end, {})

vim.api.nvim_create_user_command("AgentReview", function () require("agent.review").start() end, {})
vim.api.nvim_create_user_command("AgentReviewComment", function (o)
  local range = o.range > 0 and { o.line1, o.line2 } or nil
  require("agent.review").add_comment({ range = range })
end, { range = true })
vim.api.nvim_create_user_command("AgentReviewList", function () require("agent.review").list() end, {})
vim.api.nvim_create_user_command("AgentReviewSend", function () require("agent.review").submit() end, {})
vim.api.nvim_create_user_command("AgentReviewReset", function () require("agent.review").reset() end, {})
