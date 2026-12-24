--- Scratch git repositories for the review specs.
local h = require("helpers")
local t = require("t")

---@class tests.Repo
---@field root string
local Repo = {}
Repo.__index = Repo

---@param ... string
---@return string stdout
function Repo:git(...)
  local cmd = { "git", "-c", "protocol.file.allow=always", "-C", self.root, ... }
  local res = vim.system(cmd, { text = true }):wait()
  t.eq(res.code, 0, table.concat(cmd, " ") .. "\n" .. (res.stderr or ""))
  return vim.trim(res.stdout or "")
end

---@param path     string
---@param contents string
function Repo:write(path, contents)
  local full = self.root .. "/" .. path
  vim.fn.mkdir(vim.fs.dirname(full), "p")
  local file = h.must(io.open(full, "wb"), "can't write " .. full)
  file:write(contents)
  file:close()
end

---@param message string
---@return string sha
function Repo:commit(message)
  self:git("add", "-A")
  self:git("commit", "-q", "--allow-empty", "-m", message)
  return self:git("rev-parse", "HEAD")
end

local M = {}
local count = 0

--- A new repository on `main` without commits.
---@return tests.Repo
function M.new()
  count = count + 1
  local dir = vim.fs.joinpath(vim.fn.getcwd(-1, -1), "review-repos", tostring(count))
  vim.fn.mkdir(dir, "p")
  local repo = setmetatable({ root = h.must(vim.uv.fs_realpath(dir), "no " .. dir) }, Repo)
  repo:git("init", "-q", "-b", "main")
  repo:git("config", "user.email", "test@example.com")
  repo:git("config", "user.name", "Test")
  return repo
end

return M
