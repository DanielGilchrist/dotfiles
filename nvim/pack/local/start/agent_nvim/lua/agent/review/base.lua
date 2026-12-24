local config = require("agent.config")
local git = require("agent.review.git")
local ui = require("agent.ui")
local notify = require("utils.notify").with_title("agent review")

--- Asks what to compare with, and the other questions before a review starts.
---@class AgentReviewBase
local M = {}

--- Returns nothing to `await` from the callback, which would wait for a picker
--- to report that it closed.
---@async
---@generic T
---@param items T[]
---@param opts  vim.ui.select.Opts
---@return T?
local function select(items, opts)
  return (vim.async.await(1, function (done) vim.ui.select(items, opts, done) end))
end

---@async
---@param saved agent.review.Saved
---@return ("resume" | "start fresh")?
function M.ask_resume(saved)
  ---@type ("resume" | "start fresh")[]
  local choices = { "resume", "start fresh" }
  return select(choices, {
    prompt = ("Resume review? %d comment(s), %d file(s) marked"):format(#saved.comments, #saved.reviewed)
  })
end

--- Whether the user went elsewhere while git answered.
---@param origin agent.Origin
---@return boolean
function M.left(origin)
  return ui.left(origin, "the review", "<leader>arr")
end

---@async
---@param root   string
---@param origin agent.Origin
---@return agent.review.Commit?
local function pick_commit(root, origin)
  local commits, why = git.commits(root)
  if not commits then
    notify.warn("no commits to pick: " .. why)
    return
  end
  if M.left(origin) then return end

  return (vim.async.await(1, function (done)
    Snacks.picker.pick({
      source = "agent_review_commits",
      title = "review since commit",
      items = commits,
      format = function (item) return { { item.text } } end,
      preview = function (ctx)
        Snacks.picker.preview.cmd(git.show_cmd(root, ctx.item.sha), ctx, { ft = "git" })
      end,
      confirm = function (picker, item)
        picker:close()
        if item then vim.schedule(function () done({ kind = "commit", sha = item.sha }) end) end
      end
    })
  end))
end

---@class agent.review.Mode
---@field text string
---@field base (agent.review.WorkingTree | agent.review.Branch)? Nil when a commit is still to be picked

---@async
---@param root   string
---@param origin agent.Origin
---@return (agent.review.WorkingTree | agent.review.Branch | agent.review.Commit)?
function M.pick(root, origin)
  local branch = git.branch(root)
  if M.left(origin) then return end
  ---@type agent.review.Mode[]
  local modes = {
    { text = "Working tree (uncommitted changes)", base = { kind = "working" } },
    { text = "Since a commit…" }
  }
  if branch then
    table.insert(modes, config.review.base == "head" and 2 or 1, {
      text = ("Branch (all commits since %s)"):format(git.label(branch)),
      base = branch
    })
  end

  local mode = select(modes, {
    prompt = "Review mode:",
    format_item = function (item) return item.text end
  })
  if mode then return mode.base or pick_commit(root, origin) end
end

return M
