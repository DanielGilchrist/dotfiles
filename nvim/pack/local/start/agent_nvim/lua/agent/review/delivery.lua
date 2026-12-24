local config = require("agent.config")
local recipient = require("agent.recipient")
local format = require("agent.review.format")
local git = require("agent.review.git")
local file_utils = require("utils.file")
local notify = require("utils.notify").with_title("agent review")

--- Gets a written review to an agent.
---@class AgentReviewDelivery
local M = {}

---@async
---@param root  string
---@param entry string
local function add_local_exclude(root, entry)
  local path = git.exclude_file(root)
  if not path then return end
  for line in (file_utils.read(path) or ""):gmatch("[^\n]*") do
    if vim.trim(line) == entry then return end
  end
  file_utils.append(path, "\n" .. entry .. "\n")
end

local REVIEW_KEPT_S = 7 * 24 * 60 * 60

---@param path string
---@return boolean
local function holds_review(path)
  local file = io.open(path)
  if not file then return false end
  local first = file:read("l")
  file:close()
  return first == format.HEADING
end

--- Deletes the reviews that agents left behind.
---@param root string
local function delete_old_review_files(root)
  local pattern = "^" .. vim.pesc(config.review.review_file) .. ("%w"):rep(6) .. "$"
  for name in vim.fs.dir(root) do
    if name:match(pattern) then
      local path = vim.fs.joinpath(root, name)
      local stat = vim.uv.fs_lstat(path)
      local old = stat and stat.type == "file" and os.time() - stat.mtime.sec > REVIEW_KEPT_S
      if old and holds_review(path) then vim.uv.fs_unlink(path) end
    end
  end
end

--- Writes the review where the agent can read it, in a file of its own since
--- the agent may still work through an earlier one.
---@async
---@param root     string
---@param markdown string
---@return string? path
local function write_review_file(root, markdown)
  local start = config.review.review_file
  add_local_exclude(root, start .. "*")
  delete_old_review_files(root)
  local fd, path = vim.uv.fs_mkstemp(root .. "/" .. start .. "XXXXXX")
  if not fd then
    notify.error("could not write the review: " .. path)
    return nil
  end
  local written, why = vim.uv.fs_write(fd, markdown)
  vim.uv.fs_close(fd)
  if written == #markdown then return path end
  vim.fs.rm(path, { force = true })
  notify.error(("could not write %s: %s"):format(path, why or "the disk is full"))
  return nil
end

---@async
---@param root string
---@param text string
---@param to   string
---@return agent.Outcome? outcome nil when the review couldn't be written
function M.hand_over(root, text, to)
  local again = "The review is kept, <leader>ars sends it again"
  if config.review.delivery == "inline" then return recipient.send(to, text, again) end
  local path = write_review_file(root, text)
  if not path then return nil end
  local outcome = recipient.send(to, ("Read `%s`. It lists my review comments on your recent changes. Work through each one, then delete the file."):format(path), again)
  if outcome == "refused" then vim.fs.rm(path, { force = true }) end
  return outcome
end

return M
