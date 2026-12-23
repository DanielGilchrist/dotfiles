---@class AgentReviewConfig
---@field base        "fork" | "head"   Default diff base: the agent's fork point, or HEAD (uncommitted only)
---@field delivery    "file" | "inline" How review comments reach the agent
---@field review_file string            Filename written to the repo root in "file" delivery
---@field sign        string            Gutter sign for a commented line (≤2 cells)
---@field sign_hl     string            Highlight group for the gutter sign
---@field icon        string            Prefix glyph on the virtual note
---@field virt_hl     string            Highlight group for the virtual note
---@field range_hl    string | nil      Optional highlight spanning the commented range
---@field editing_hl  string            Highlight for the lines being commented on while the editor is open

---@class AgentGenerateKeys
---@field accept_all  string Global: accept every pending hunk in every buffer, saving them
---@field decline_all string Global: decline every pending hunk in every buffer, saving them
---@field accept      string Buffer-local: accept the hunk under the cursor
---@field decline     string Buffer-local: decline the hunk under the cursor
---@field next        string Buffer-local: next hunk
---@field prev        string Buffer-local: previous hunk

---@class AgentGenerateConfig
---@field model string            Claude model alias for inline generation
---@field keys  AgentGenerateKeys

---@class AgentConfig
---@field worktrees_dir         string            Path to the worktrees parent directory
---@field default_keymap_prefix string            Leader-prefixed key prefix for all bindings
---@field review                AgentReviewConfig
---@field generate              AgentGenerateConfig

local prefix = "<leader>a"

---@type AgentConfig
local M = {
  worktrees_dir = vim.env.HOME .. "/worktrees",
  default_keymap_prefix = prefix,
  review = {
    base = "fork",
    delivery = "file",
    review_file = ".agent-review.md",
    sign = "▌",
    sign_hl = "DiagnosticInfo",
    icon = "▌",
    virt_hl = "Comment",
    range_hl = nil,
    editing_hl = "Visual"
  },
  generate = {
    model = "sonnet",
    keys = {
      accept_all = prefix .. "y",
      decline_all = prefix .. "x",
      accept = prefix .. "Y",
      decline = prefix .. "X",
      next = "]h",
      prev = "[h"
    }
  }
}

return M
