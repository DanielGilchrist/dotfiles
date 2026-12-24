local proc = require("agent.proc")

--- What a review asks git.
---@class AgentReviewGit
local M = {}

---@class agent.review.LineCounts
---@field add integer
---@field del integer

---@class agent.review.Changed
---@field kind   "changed"
---@field path   string Relative to the repository
---@field counts agent.review.LineCounts? Nil for a binary file

---@class agent.review.Renamed
---@field kind   "renamed" Or copied, when git is configured to look for that
---@field path   string
---@field from   string
---@field counts agent.review.LineCounts?

---@class agent.review.Untracked
---@field kind   "untracked"
---@field path   string
---@field counts agent.review.LineCounts? Nil when it is binary, big or not a file

---@class agent.review.Refs
---@field current string? The branch checked out
---@field targets table<string, string?> Each ref's full name, and the one it stands for or ""

local TIMEOUT_MS = 30000
local EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
local MAX_COUNTED_BYTES = 1024 * 1024
local UPSTREAM = "@{upstream}"

---@async
---@param root string
---@param ...  string
---@return_overload string
---@return_overload nil, string
local function git(root, ...)
  local out, why = proc.run({ "git", ... }, { cwd = root, timeout_ms = TIMEOUT_MS, raw = true })
  if out then return out end
  return nil, why
end

--- For tasks run side by side, whose failure is awaited.
---@async
---@param root string
---@param ...  string
---@return string
local function git_or_fail(root, ...)
  local out, why = git(root, ...)
  return out or error(why, 0)
end

---@async
---@param root string
---@param ...  string
---@return_overload string
---@return_overload nil, string
local function git_line(root, ...)
  local out, why = git(root, ...)
  if out then return (out:gsub("\n$", "")) end
  return nil, why
end

--- The toplevel of the repository `dir` is in.
---@async
---@param dir string
---@return_overload string
---@return_overload nil, string
function M.root(dir)
  return git_line(dir, "rev-parse", "--show-toplevel")
end

---@param out string
---@return string[] ordered with "origin" first
local function parse_remotes(out)
  local names = vim.split(out, "\n", { trimempty = true })
  table.sort(names, function (a, b)
    if a == "origin" or b == "origin" then return a == "origin" and b ~= "origin" end
    return a < b
  end)
  return names
end

---@param out string
---@return agent.review.Refs
local function parse_refs(out)
  ---@type agent.review.Refs
  local refs = { targets = {} }
  for name, target, head in out:gmatch("([^\t\n]+)\t([^\t\n]*)\t([^\n]*)") do
    refs.targets[name] = target
    if head == "*" then refs.current = name:match("^refs/heads/(.+)$") end
  end
  return refs
end

--- The branches the current one may have left, likeliest first.
---@param remotes string[]
---@param refs    agent.review.Refs
---@return string[]
local function trunks(remotes, refs)
  local candidates = {}
  for _, remote in ipairs(remotes) do
    for _, name in ipairs({ "HEAD", "main", "master" }) do
      candidates[#candidates + 1] = "refs/remotes/" .. remote .. "/" .. name
    end
  end
  vim.list_extend(candidates, { "refs/heads/main", "refs/heads/master" })
  local found = {}
  for _, name in ipairs(candidates) do
    local target = refs.targets[name]
    if target then found[#found + 1] = target ~= "" and target or name end
  end
  return found
end

---@param remotes string[]
---@param refs    agent.review.Refs
---@return boolean
local function on_trunk(remotes, refs)
  local branch = refs.current
  if not branch then return false end
  if branch == "main" or branch == "master" then return true end
  return vim.iter(remotes):any(function (remote)
    local start = "refs/remotes/" .. remote .. "/"
    return refs.targets[start .. "HEAD"] == start .. branch
  end)
end

--- Where the current branch left another, unless it has no commits of its own.
---@async
---@param root string
---@return agent.review.Branch?
function M.branch(root)
  local asked = {
    vim.async.run(git_line, root, "remote"),
    vim.async.run(git_line, root, "for-each-ref", "--format=%(refname)%09%(symref)%09%(HEAD)", "refs/heads", "refs/remotes"),
    vim.async.run(git_line, root, "rev-parse", "HEAD")
  }
  local remotes = parse_remotes(vim.async.await(asked[1]) or "")
  local refs = parse_refs(vim.async.await(asked[2]) or "")
  local head = vim.async.await(asked[3])
  if on_trunk(remotes, refs) then return nil end
  for _, ref in ipairs(vim.list_extend(trunks(remotes, refs), { UPSTREAM })) do
    local fork = git_line(root, "merge-base", "HEAD", ref)
    if fork then return fork ~= head and { kind = "branch", ref = ref } or nil end
  end
end

---@param base agent.review.WorkingTree | agent.review.Branch | agent.review.Commit
---@return string
function M.label(base)
  if base.kind == "working" then return "working tree" end
  if base.kind == "commit" then return base.sha:sub(1, 8) end
  return (base.ref:gsub("^refs/heads/", ""):gsub("^refs/remotes/", ""))
end

--- The revision to compare the working tree with now. A branch moves when it
--- is rebased, and a repository without commits gets its first one.
---@async
---@param root string
---@param base agent.review.WorkingTree | agent.review.Branch | agent.review.Commit
---@return_overload string
---@return_overload nil, string
function M.resolve(root, base)
  if base.kind == "working" then
    local head, why = git_line(root, "rev-parse", "--revs-only", "HEAD")
    if not head then return nil, why end
    return head ~= "" and "HEAD" or EMPTY_TREE
  end
  if base.kind == "commit" then return git_line(root, "rev-parse", "--verify", base.sha .. "^{commit}") end
  return git_line(root, "merge-base", "HEAD", base.ref)
end

---@async
---@param root string
---@return_overload { sha: string, text: string }[]
---@return_overload nil, string
function M.commits(root)
  local out, why = git(root, "log", "-z", "--no-show-signature", "--max-count=100", "--format=%H %h %s")
  if not out then return nil, why end
  local entries = {}
  for sha, text in out:gmatch("(%x+) ([^%z]*)") do
    entries[#entries + 1] = { sha = sha, text = text }
  end
  return entries
end

---@param out string What `git diff --numstat -z` printed
---@return (agent.review.Changed | agent.review.Renamed)[]
local function parse_numstat(out)
  local files, at = {}, 1
  while at <= #out do
    local _, stop, added, deleted, path = out:find("^(%S+)\t(%S+)\t([^%z]*)%z", at)
    assert(stop, "git printed a change that can't be read")
    local add, del = tonumber(added), tonumber(deleted)
    local counts = add and del and { add = add, del = del } or nil
    if path ~= "" then
      files[#files + 1] = { kind = "changed", path = path, counts = counts }
    else
      local _, past, from, to = out:find("^([^%z]+)%z([^%z]+)%z", stop + 1)
      assert(past, "git printed a rename that can't be read")
      files[#files + 1] = { kind = "renamed", path = to, from = from, counts = counts }
      stop = past
    end
    at = stop + 1
  end
  return files
end

--- Counts lines as git does. Runs in another thread, so it uses no upvalues.
---@param paths uv.threadargs Separated by NULs
---@param limit uv.threadargs Bytes above which a file isn't counted
---@return string counts Separated by spaces, "-" when there is none
local function count_lines(paths, limit)
  local counts = {}
  for path in tostring(paths):gmatch("[^%z]+") do
    local stat = vim.uv.fs_lstat(path)
    local file = stat and stat.type == "file" and stat.size <= limit and io.open(path, "rb")
    local text = file and file:read("*a")
    if file then file:close() end
    local count = "-"
    if text and not text:sub(1, 8000):find("%z") then
      local _, ends = text:gsub("\n", "")
      count = tostring(ends + (text:find("[^\n]$") and 1 or 0))
    end
    counts[#counts + 1] = count
  end
  return table.concat(counts, " ")
end

--- Resumes where the editor's API can be called.
---@async
---@param root  string
---@param paths string[]
---@return agent.review.Untracked[]
local function untracked(root, paths)
  local full = vim.tbl_map(function (path) return root .. "/" .. path end, paths)
  local counted = vim.async.await(function (done)
    vim.uv.new_work(count_lines, done):queue(table.concat(full, "\0"), MAX_COUNTED_BYTES)
  end)
  vim.async.await(1, vim.schedule)
  local counts = vim.split(counted, " ")
  local files = {}
  for i, path in ipairs(paths) do
    local add = tonumber(counts[i])
    files[i] = { kind = "untracked", path = path, counts = add and { add = add, del = 0 } or nil }
  end
  return files
end

---@async
---@param root string
---@param rev  string
---@return_overload (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]
---@return_overload nil, string
function M.changed(root, rev)
  local diff = vim.async.run(git_or_fail, root, "diff", "--numstat", "-z", rev, "--")
  local listing = vim.async.run(git_or_fail, root, "ls-files", "-z", "--others", "--exclude-standard")
  local compared, out = vim.async.pawait(diff)
  local listed, others = vim.async.pawait(listing)
  if not compared then return nil, tostring(out) end
  if not listed then return nil, tostring(others) end

  ---@type (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]
  local files = parse_numstat(out)
  local seen = {}
  for _, file in ipairs(files) do seen[file.path] = true end
  local new = {}
  for path in others:gmatch("[^%z]+") do
    path = path:gsub("/$", "")
    if not seen[path] then new[#new + 1] = path end
  end
  return vim.list_extend(files, untracked(root, new))
end

local UNTRACKED_DIFF = [[
cd "$1" || exit
if [ -d "$2" ]; then echo "$2 is a directory, git doesn't list what is in it"
else git diff --no-ext-diff --no-textconv --no-index -- /dev/null "$2" || true
fi
]]

--- The command that prints the diff of one file.
---@param root string
---@param rev  string
---@param file agent.review.Changed | agent.review.Renamed | agent.review.Untracked
---@return string[]
function M.diff_cmd(root, rev, file)
  if file.kind == "untracked" then
    return { "sh", "-c", UNTRACKED_DIFF, "sh", root, file.path }
  end
  local cmd = { "git", "--literal-pathspecs", "-C", root, "diff", "--no-ext-diff", "--no-textconv", rev, "--" }
  if file.kind == "renamed" then cmd[#cmd + 1] = file.from end
  cmd[#cmd + 1] = file.path
  return cmd
end

---@param root string
---@param sha  string
---@return string[]
function M.show_cmd(root, sha)
  return { "git", "-C", root, "show", "--stat", sha }
end

--- The file listing what git ignores in this repository on this machine only.
---@async
---@param root string
---@return string?
function M.exclude_file(root)
  local path = git_line(root, "rev-parse", "--git-path", "info/exclude")
  return path and vim.fs.abspath(path, { cwd = root })
end

return M
