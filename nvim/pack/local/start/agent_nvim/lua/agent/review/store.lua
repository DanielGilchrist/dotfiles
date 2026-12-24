local is = require("utils.is")

--- Keeps the unfinished review of each repository on disk. A save replaces the
--- one before it whole or not at all, and never one that can't be read.
---
--- Each format has a directory of its own, since a Neovim started before an
--- update goes on saving the way it did. The unversioned one is only read when
--- there is no newer save, and only ever renamed: it is moved out of the way
--- once it is saved anew, so one found beside a newer save was written since.
---@class AgentReviewStore
local M = {}

---@class agent.review.WorkingTree
---@field kind "working"

---@class agent.review.Branch
---@field kind "branch"
---@field ref  string What the reviewed branch left, as git names it in full

---@class agent.review.Commit
---@field kind "commit"
---@field sha  string

---@class agent.review.WholeFile
---@field kind "file"

---@class agent.review.Lines
---@field kind "lines"
---@field lnum integer
---@field code string[] The lines as they were when commented on

---@class agent.review.Comment
---@field path   string Relative to the repository
---@field ft     string
---@field text   string
---@field anchor agent.review.WholeFile | agent.review.Lines

---@class agent.review.Notes
---@field reviewed string[] Paths relative to the repository
---@field comments agent.review.Comment[]
---@field message? string

---@class agent.review.Saved: agent.review.Notes
---@field base agent.review.WorkingTree | agent.review.Branch | agent.review.Commit

---@class agent.review.NotFound
---@field kind "none"

---@class agent.review.Readable
---@field kind  "saved"
---@field saved agent.review.Saved

---@class agent.review.Unreadable
---@field kind "unreadable"
---@field path string
---@field why  string

---@param text string
---@return string? message nil when there is nothing in it
function M.message(text)
  local trimmed = vim.trim(text)
  if trimmed ~= "" then return trimmed end
end

---@param what string
---@param is_a string
---@return string
local function isnt(what, is_a)
  return ("%s isn't %s"):format(what, is_a)
end

---@param value unknown
---@param what  string
---@return string
local function string_in(value, what)
  if is.string(value) then return value end
  error(isnt(what, "a string"), 0)
end

---@param value unknown
---@param what  string
---@return table
local function table_in(value, what)
  if is.table(value) then return value end
  error(isnt(what, "a table"), 0)
end

---@generic T
---@param value unknown
---@param what  string
---@param item  fun(value: unknown, what: string): T
---@return T[]
local function list_in(value, what, item)
  local list = table_in(value, what)
  if next(list) ~= nil and not vim.islist(list) then error(isnt(what, "a list"), 0) end
  local out = {}
  for i, raw in ipairs(list) do out[i] = item(raw, ("%s[%d]"):format(what, i)) end
  return out
end

---@param value unknown
---@param what  string
---@return string
local function path_in(value, what)
  local path = string_in(value, what)
  local outside = path == "" or vim.startswith(path, "/") or vim.list_contains(vim.split(path, "/"), "..")
  if outside then error(isnt(what, "a path in the repository"), 0) end
  return path
end

---@param value unknown
---@param what  string
---@return integer
local function line_in(value, what)
  if is.integer(value) and value >= 1 then return value end
  error(isnt(what, "a line number"), 0)
end

---@param value unknown
---@return string?
local function message_in(value)
  if value ~= nil then return M.message(string_in(value, "message")) end
end

---@param value unknown
---@param what  string
---@return agent.review.WholeFile | agent.review.Lines
local function anchor_in(value, what)
  local raw = table_in(value, what)
  if raw.kind == "file" then return { kind = "file" } end
  if raw.kind ~= "lines" then error(isnt(what .. ".kind", "known"), 0) end
  return {
    kind = "lines",
    lnum = line_in(raw.lnum, what .. ".lnum"),
    code = list_in(raw.code, what .. ".code", string_in)
  }
end

---@param value unknown
---@return agent.review.WorkingTree | agent.review.Branch | agent.review.Commit
local function base_in(value)
  local raw = table_in(value, "base")
  if raw.kind == "working" then return { kind = "working" } end
  if raw.kind == "branch" then return { kind = "branch", ref = string_in(raw.ref, "base.ref") } end
  if raw.kind == "commit" then return { kind = "commit", sha = string_in(raw.sha, "base.sha") } end
  error(isnt("base.kind", "known"), 0)
end

---@param value unknown
---@param what  string
---@return agent.review.Comment
local function comment_in(value, what)
  local raw = table_in(value, what)
  return {
    path = path_in(raw.path, what .. ".path"),
    ft = string_in(raw.ft, what .. ".ft"),
    text = string_in(raw.text, what .. ".text"),
    anchor = anchor_in(raw.anchor, what .. ".anchor")
  }
end

---@param raw table
---@return agent.review.Saved
local function current_format(raw)
  return {
    base = base_in(raw.base),
    reviewed = list_in(raw.reviewed, "reviewed", path_in),
    comments = list_in(raw.comments, "comments", comment_in),
    message = message_in(raw.message)
  }
end

local ESCAPES = { a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v" }

--- The unversioned format kept the names git printed quoted as they were.
---@param value unknown
---@param what  string
---@return string
local function quoted_path_in(value, what)
  local path = string_in(value, what)
  local quoted = path:match('^"(.*)"$')
  if not quoted then return path_in(path, what) end
  return path_in((quoted:gsub("\\(.)([0-7]?[0-7]?)", function (escape, rest)
    local byte = #rest == 2 and tonumber(escape .. rest, 8)
    if byte then return string.char(byte) end
    return (ESCAPES[escape] or escape) .. rest
  end)), what)
end

---@param value unknown
---@param what  string
---@return agent.review.Comment
local function unversioned_comment_in(value, what)
  local raw = table_in(value, what)
  ---@type agent.review.WholeFile | agent.review.Lines
  local anchor = { kind = "file" }
  if raw.file_level ~= true then
    anchor = {
      kind = "lines",
      lnum = line_in(raw.lnum, what .. ".lnum"),
      code = list_in(raw.code, what .. ".code", string_in)
    }
  end
  return {
    path = path_in(raw.relpath, what .. ".relpath"),
    ft = string_in(raw.ft, what .. ".ft"),
    text = string_in(raw.text, what .. ".text"),
    anchor = anchor
  }
end

---@param raw table
---@return agent.review.Saved
local function unversioned_format(raw)
  local base = string_in(raw.base, "base")
  return {
    base = base == "HEAD" and { kind = "working" } or { kind = "commit", sha = base },
    reviewed = list_in(raw.reviewed, "reviewed", quoted_path_in),
    comments = list_in(raw.comments, "comments", unversioned_comment_in),
    message = message_in(raw.message)
  }
end

---@param saved agent.review.Saved
---@return string
local function encode(saved)
  return vim.json.encode({
    base = saved.base,
    reviewed = saved.reviewed,
    comments = saved.comments,
    message = saved.message
  }, { sort_keys = true })
end

---@param root string
---@return string path, string unversioned
local function paths_of(root)
  local dir = vim.fn.stdpath("data") .. "/agent_review/"
  local name = root:gsub("[/\\]", "%%") .. ".json"
  return dir .. "v2/" .. name, dir .. name
end

---@param path string
---@return_overload string
---@return_overload nil, string? why Nil when there is no such file
local function contents(path)
  local fd, why, code = vim.uv.fs_open(path, "r", 0)
  if not fd then return nil, code ~= "ENOENT" and why or nil end
  local stat, unknown = vim.uv.fs_fstat(fd)
  local text, unread = nil, unknown
  if stat then text, unread = vim.uv.fs_read(fd, stat.size) end
  vim.uv.fs_close(fd)
  return text, unread
end

---@param path   string
---@param format fun(raw: table): agent.review.Saved
---@return agent.review.NotFound | agent.review.Readable | agent.review.Unreadable found
---@return string? text
local function load(path, format)
  local text, why = contents(path)
  if not text then
    if not why then return { kind = "none" } end
    return { kind = "unreadable", path = path, why = why }
  end
  local ok, saved = pcall(function () return format(table_in(vim.json.decode(text), "the review")) end)
  if not ok then return { kind = "unreadable", path = path, why = tostring(saved) }, text end
  return { kind = "saved", saved = saved }, text
end

---@param root string
---@return agent.review.NotFound | agent.review.Readable | agent.review.Unreadable
function M.read(root)
  local path, unversioned = paths_of(root)
  local found = load(path, current_format)
  if found.kind ~= "none" then return found end
  return (load(unversioned, unversioned_format))
end

---@param path string
---@return_overload true
---@return_overload false, string
local function make_directory(path)
  local made, why = pcall(vim.fn.mkdir, path, "p")
  if made then return true end
  return false, tostring(why)
end

--- Moves a file into a directory beside it, where nothing reads or replaces it.
---@param path string
---@return_overload true, string? target Nil when there was no file
---@return_overload false, string
local function set_aside(path)
  if not vim.uv.fs_lstat(path) then return true end
  local dir, name = vim.fs.dirname(path) .. "/kept", vim.fs.basename(path)
  local target, n = dir .. "/" .. name, 1
  while vim.uv.fs_lstat(target) do
    n = n + 1
    target = ("%s%d/%s"):format(dir, n, name)
  end
  local made, unmade = make_directory(vim.fs.dirname(target))
  if not made then return false, unmade end
  local renamed, why = vim.uv.fs_rename(path, target)
  if renamed then return true, target end
  return false, why
end

---@param path string
---@param text string
---@return_overload true
---@return_overload false, string
local function replace(path, text)
  local fresh = ("%s/%d.tmp"):format(vim.fs.dirname(path), vim.uv.os_getpid())
  local fd, unopened = vim.uv.fs_open(fresh, "w", 384)
  if not fd then return false, unopened end
  local written, why = vim.uv.fs_write(fd, text)
  if written and written < #text then why = "the disk is full" end
  if not why then
    local _, unsynced = vim.uv.fs_fsync(fd)
    why = unsynced
  end
  vim.uv.fs_close(fd)
  if not why then
    local _, unrenamed = vim.uv.fs_rename(fresh, path)
    why = unrenamed
  end
  if not why then return true end
  vim.uv.fs_unlink(fresh)
  return false, why
end

---@param root  string
---@param saved agent.review.Saved
---@return_overload true
---@return_overload false, string
function M.write(root, saved)
  local path, unversioned = paths_of(root)
  local text = encode(saved)
  local found, before = load(path, current_format)
  if before == text then return true end
  if found.kind == "unreadable" then
    local moved, why = set_aside(path)
    if not moved then return false, why end
  end
  local made, unmade = make_directory(vim.fs.dirname(path))
  if not made then return false, unmade end
  local replaced, why = replace(path, text)
  if not replaced then return false, why end
  if found.kind == "none" then set_aside(unversioned) end
  return true
end

---@param root string
---@return_overload true, string? kept Where a review saved by an older version went
---@return_overload false, string
function M.clear(root)
  local path, unversioned = paths_of(root)
  local gone, why, code = vim.uv.fs_unlink(path)
  if not gone and code ~= "ENOENT" then return false, why end
  return set_aside(unversioned)
end

return M
