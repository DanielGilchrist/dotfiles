local config = require("agent.config")

---@class AgentKeymaps
local M = {}

function M.register()
  local prefix = config.default_keymap_prefix
  local agent = function () return require("agent") end
  local review = function () return require("agent.review") end

  ---@param suffix string
  ---@param fn     fun()
  ---@param desc   string
  ---@param mode?  string | string[]
  local function map(suffix, fn, desc, mode)
    vim.keymap.set(mode or "n", prefix .. suffix, fn, { desc = desc, silent = true })
  end

  vim.keymap.set({ "n", "x" }, prefix, "", { desc = "+agent" })
  vim.keymap.set({ "n", "x" }, prefix .. "r", "", { desc = "+review" })

  vim.keymap.set({ "n", "i", "t", "x" }, "<C-.>", function () agent().toggle() end, {
    desc = "agent: toggle active",
    silent = true
  })

  vim.keymap.set("t", "<C-S-x>", function () agent().edit_scrollback() end, {
    desc = "agent: edit scrollback",
    silent = true
  })

  map("n", function () agent().new_agent() end, "new (worktree)")
  map("N", function () agent().new_agent_no_prompt() end, "new (worktree, no prompt)")
  map("c", function () agent().checkout_agent() end, "checkout branch (attach or create worktree)")
  map("s", function () agent().new_repo_session() end, "new (repo cwd)")
  map("o", function () agent().open_or_pick() end, "open/pick")
  map("v", function () agent().send_visual() end, "comment on selection", "x")
  map("p", function () require("agent.composer").show() end, "prompt")
  map("k", function () agent().kill_agent() end, "kill agent")
  map("d", function () agent().spawn_dev() end, "spawn dev server")
  map("b", function () agent().edit_scrollback() end, "scrollback in a buffer")
  map("g", function () require("agent.generate").generate() end, "generate at cursor / rewrite selection", { "n", "x" })
  map("G", function () require("agent.generate").follow_up() end, "follow up on hunk under cursor / last generation", { "n", "x" })
  map("f", function () require("agent.generate").fix() end, "fix diagnostics on line")
  map("h", function () require("agent.generate.picker").open() end, "pending hunks")
  local keys = config.generate.keys
  local hunks = function () return require("agent.generate.hunks") end
  vim.keymap.set("n", keys.accept_all, function () hunks().accept_all() end, { desc = "accept all pending changes", silent = true })
  vim.keymap.set("n", keys.decline_all, function () hunks().decline_all() end, { desc = "decline all pending changes", silent = true })
  map("l", function () require("agent.generate").show_log() end, "last generation log")

  ---@param suffix string
  ---@param fn     fun()
  ---@param desc   string
  ---@param mode?  string | string[]
  local function rmap(suffix, fn, desc, mode)
    vim.keymap.set(mode or "n", prefix .. "r" .. suffix, fn, { desc = desc, silent = true })
  end
  rmap("r", function () review().start() end, "start / stop review")
  rmap("f", function () review().changed_files() end, "file picker")
  rmap("m", function () review().toggle_reviewed() end, "mark file reviewed")
  rmap("c", function () review().add_comment() end, "comment", { "n", "x" })
  rmap("C", function () review().add_file_comment() end, "comment on whole file")
  rmap("g", function () review().set_message() end, "overview message")
  rmap("l", function () review().list() end, "jump to comment")
  rmap("e", function () review().edit_comment() end, "edit comment")
  rmap("d", function () review().remove_at_cursor() end, "delete comment")
  rmap("s", function () review().submit() end, "send to agent")

  vim.keymap.set("n", "]r", function () review().next_hunk() end, { desc = "review: next change", silent = true })
  vim.keymap.set("n", "[r", function () review().prev_hunk() end, { desc = "review: prev change", silent = true })

  for i = 1, 9 do
    map(tostring(i), function () agent().send_choice(i) end, "choice " .. i)
  end
end

return M
