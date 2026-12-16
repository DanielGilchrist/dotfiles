--- Highlight groups for generation, defined on require and again on every
--- colorscheme change, so any module drawing with them requires this first.
---@class AgentGenerateHighlights
local M = {}

---@type table<string, vim.api.keyset.get_hl_info> what each computed group was last set to
local computed = {}

--- Removed words keep the removed lines' background, made to stand out.
---@return vim.api.keyset.highlight
local function removed_changed()
  local deleted = vim.api.nvim_get_hl(0, { name = "DiffDelete", link = false })
  local removed = vim.api.nvim_get_hl(0, { name = "Removed", link = false })
  return { fg = removed.fg or deleted.fg, bg = deleted.bg, bold = true }
end

--- A computed group follows the groups it comes from when the colorscheme
--- changes, unless the user has set it to something else.
---@param name string
---@param spec vim.api.keyset.highlight
local function derive(name, spec)
  local current = vim.api.nvim_get_hl(0, { name = name })
  if not (vim.tbl_isempty(current) or vim.deep_equal(current, computed[name])) then return end
  vim.api.nvim_set_hl(0, name, spec)
  computed[name] = vim.api.nvim_get_hl(0, { name = name })
end

local function define()
  vim.api.nvim_set_hl(0, "AgentGenerate", { link = "DiffAdd", default = true })
  vim.api.nvim_set_hl(0, "AgentGenerateStatus", { link = "DiagnosticVirtualTextInfo", default = true })
  vim.api.nvim_set_hl(0, "AgentGeneratePending", { link = "Visual", default = true })
  vim.api.nvim_set_hl(0, "AgentGenerateRemoved", { link = "DiffDelete", default = true })
  vim.api.nvim_set_hl(0, "AgentGenerateHunkSign", { link = "Added", default = true })
  vim.api.nvim_set_hl(0, "AgentGenerateChanged", { link = "DiffText", default = true })
  derive("AgentGenerateRemovedChanged", removed_changed())
  vim.api.nvim_set_hl(0, "AgentGenerateNote", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "AgentGenerateHint", { link = "NonText", default = true })
  vim.api.nvim_set_hl(0, "AgentGenerateStatusline", { link = "DiagnosticWarn", default = true })
  vim.api.nvim_set_hl(0, "AgentGeneratePrompt", { link = "NormalFloat", default = true })
  vim.api.nvim_set_hl(0, "AgentGeneratePromptBorder", { link = "DiagnosticInfo", default = true })
end

define()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("agent_generate_highlights", {}),
  callback = define
})

return M
