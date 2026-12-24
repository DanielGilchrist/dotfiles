local t = require("t")
local h = require("helpers")
local repos = require("review_repo")
local git = require("agent.review.git")

local ODD = "od d/\"q\"\t\\ü\n[a]*.txt"
local GONE = ("deadbeef"):rep(5)

---@generic T, R
---@param fn  async fun(...: T...): R...
---@param ... T...
---@return R...
local function wait(fn, ...)
  return vim.async.run(fn, ...):wait(5000)
end

---@param lines integer
---@param word? string
---@return string
local function numbered(lines, word)
  local out = {}
  for i = 1, lines do out[i] = (word or "line ") .. i .. "\n" end
  return table.concat(out)
end

---@param repo tests.Repo
---@param rev  string
---@return table<string, agent.review.Changed | agent.review.Renamed | agent.review.Untracked>
local function changed(repo, rev)
  local files, why = wait(git.changed, repo.root, rev)
  local by_path = {}
  for _, file in ipairs(h.must(files, why or "no files")) do
    t.eq(by_path[file.path], nil, "listed twice: " .. file.path)
    by_path[file.path] = file
  end
  return by_path
end

t.test("each kind of change is listed once, by its real name", function ()
  local repo = repos.new()
  local other = repos.new()
  other:commit("other")
  repo:write("edited " .. ODD, "a\n")
  repo:write("moved " .. ODD, numbered(20))
  repo:write("binary", "a\0b")
  repo:write("removed", "a\nb\n")
  repo:write("untracked now", "a\n")
  local before = repo:commit("one")
  repo:write("edited " .. ODD, "b\nc\n")
  vim.uv.fs_rename(repo.root .. "/moved " .. ODD, repo.root .. "/new name\r\n")
  repo:write("new name\r\n", numbered(20) .. "more\n")
  repo:write("binary", "a\0c")
  vim.uv.fs_unlink(repo.root .. "/removed")
  repo:git("submodule", "--quiet", "add", other.root, "sub module")
  repo:git("add", "-A")
  repo:git("rm", "-q", "--cached", "untracked now")
  repo:write(ODD, "a\nb")
  repo:write("untracked binary", "a\0b\n")
  repo:write("empty", "")
  repo:write("big", ("x\n"):rep(600 * 1024))
  vim.uv.fs_symlink("/", repo.root .. "/link")
  vim.fn.system({ "git", "init", "-q", repo.root .. "/nested" })
  repo:write("nested/a", "a\n")

  t.eq(changed(repo, before), {
    ["edited " .. ODD] = { kind = "changed", path = "edited " .. ODD, counts = { add = 2, del = 1 } },
    ["new name\r\n"] = { kind = "renamed", path = "new name\r\n", from = "moved " .. ODD, counts = { add = 1, del = 0 } },
    ["binary"] = { kind = "changed", path = "binary" },
    ["removed"] = { kind = "changed", path = "removed", counts = { add = 0, del = 2 } },
    ["untracked now"] = { kind = "changed", path = "untracked now", counts = { add = 0, del = 1 } },
    [".gitmodules"] = { kind = "changed", path = ".gitmodules", counts = { add = 3, del = 0 } },
    ["sub module"] = { kind = "changed", path = "sub module", counts = { add = 1, del = 0 } },
    [ODD] = { kind = "untracked", path = ODD, counts = { add = 2, del = 0 } },
    ["untracked binary"] = { kind = "untracked", path = "untracked binary" },
    ["empty"] = { kind = "untracked", path = "empty", counts = { add = 0, del = 0 } },
    ["big"] = { kind = "untracked", path = "big" },
    ["link"] = { kind = "untracked", path = "link" },
    ["nested"] = { kind = "untracked", path = "nested" }
  })
end)

t.test("a copy is listed with what it was copied from, when git looks for copies", function ()
  local repo = repos.new()
  repo:git("config", "diff.renames", "copies")
  repo:write("a", numbered(20))
  repo:commit("one")
  repo:write("a", numbered(21))
  repo:write("b", numbered(20))
  repo:git("add", "-A")
  t.eq(changed(repo, "HEAD"), {
    a = { kind = "changed", path = "a", counts = { add = 1, del = 0 } },
    b = { kind = "renamed", path = "b", from = "a", counts = { add = 0, del = 0 } }
  })
end)

t.test("a file in conflict is listed once", function ()
  local repo = repos.new()
  repo:write("a", "a\n")
  repo:commit("one")
  repo:git("checkout", "-q", "-b", "topic")
  repo:write("a", "b\n")
  repo:commit("two")
  repo:git("checkout", "-q", "main")
  repo:write("a", "c\n")
  repo:commit("three")
  vim.fn.system({ "git", "-C", repo.root, "merge", "topic" })
  t.eq(changed(repo, "HEAD"), { a = { kind = "changed", path = "a", counts = { add = 4, del = 0 } } })
end)

t.test("a listing that fails says why", function ()
  local repo = repos.new()
  local files, why = wait(git.changed, repo.root, GONE)
  t.eq(files, nil)
  t.ok(h.must(why, "no reason"):find("bad object " .. GONE, 1, true), why or "")
end)

t.test("the diff of a file shows only that file, whatever its name", function ()
  local repo = repos.new()
  repo:write("[a].txt", "a\n")
  repo:write("a.txt", "a\n")
  repo:write("old", numbered(20))
  repo:commit("one")
  repo:write("[a].txt", "bracketed\n")
  repo:write("a.txt", "plain\n")
  repo:git("mv", "old", "new")
  repo:write("new", numbered(20) .. "more\n")
  repo:write(ODD, "untracked\n")
  local files = changed(repo, "HEAD")
  ---@param path string
  ---@return string[]
  local function edits(path)
    local cmd = git.diff_cmd(repo.root, "HEAD", h.must(files[path], "not listed: " .. path))
    local res = vim.system(cmd, { text = true }):wait()
    t.eq({ res.code, res.stderr }, { 0, "" })
    return vim.tbl_filter(function (line) return line:match("^[-+]%w") ~= nil end, vim.split(res.stdout or "", "\n"))
  end
  t.eq(edits("[a].txt"), { "-a", "+bracketed" })
  t.eq(edits("new"), { "+more" })
  t.eq(edits(ODD), { "+untracked" })
end)

t.test("a diff is git's own, whatever program is set up to show one", function ()
  for _, program in ipairs({ "diff.external", "diff.loud.command", "diff.loud.textconv" }) do
    local repo = repos.new()
    repo:write(".gitattributes", "* diff=loud\n")
    repo:write("a.txt", "a\n")
    repo:commit("one")
    repo:write("a.txt", "b\n")
    repo:write("new.txt", "c\n")
    repo:git("config", program, "echo program")
    local files = changed(repo, "HEAD")
    for path, line in pairs({ ["a.txt"] = "+b", ["new.txt"] = "+c" }) do
      local cmd = git.diff_cmd(repo.root, "HEAD", h.must(files[path], "not listed: " .. path))
      local out = vim.system(cmd, { text = true }):wait().stdout or ""
      t.ok(vim.list_contains(vim.split(out, "\n"), line), program .. " showed " .. path .. ":\n" .. out)
    end
  end
end)

t.test("a directory listed as one untracked file says so in place of a diff", function ()
  local repo = repos.new()
  repo:commit("one")
  vim.fn.system({ "git", "init", "-q", repo.root .. "/nested" })
  vim.uv.fs_symlink("nested", repo.root .. "/link")
  local files = changed(repo, "HEAD")
  for _, path in ipairs({ "nested", "link" }) do
    local cmd = git.diff_cmd(repo.root, "HEAD", h.must(files[path], "not listed: " .. path))
    local res = vim.system(cmd, { text = true }):wait()
    t.eq({ res.code, res.stdout, res.stderr }, { 0, path .. " is a directory, git doesn't list what is in it\n", "" })
  end
end)

---@return tests.Repo repo on a branch with a commit of its own
local function on_a_branch()
  local repo = repos.new()
  repo:commit("one")
  repo:git("checkout", "-q", "-b", "topic")
  repo:commit("two")
  return repo
end

t.test("a branch is compared with the remote's default before a local one", function ()
  local repo = on_a_branch()
  t.eq(wait(git.branch, repo.root), { kind = "branch", ref = "refs/heads/main" })
  repo:git("update-ref", "refs/remotes/fork/main", "main")
  t.eq(wait(git.branch, repo.root), { kind = "branch", ref = "refs/heads/main" })
  repo:git("remote", "add", "fork", "/nowhere")
  t.eq(wait(git.branch, repo.root), { kind = "branch", ref = "refs/remotes/fork/main" })
  repo:git("remote", "add", "origin", "/nowhere")
  repo:git("update-ref", "refs/remotes/origin/trunk", "main")
  repo:git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/trunk")
  local base = h.must(wait(git.branch, repo.root), "no branch")
  t.eq(base, { kind = "branch", ref = "refs/remotes/origin/trunk" })
  t.eq(git.label(base), "origin/trunk")
  repo:git("checkout", "-q", "-b", "trunk", "main")
  repo:commit("three")
  t.eq(wait(git.branch, repo.root), nil, "on the default branch")
end)

t.test("a branch without a trunk is compared with its upstream", function ()
  local repo = on_a_branch()
  repo:git("branch", "-m", "main", "base")
  repo:git("branch", "--set-upstream-to=base")
  t.eq(wait(git.branch, repo.root), { kind = "branch", ref = "@{upstream}" })
end)

t.test("a branch without commits of its own has nothing to compare", function ()
  local repo = repos.new()
  t.eq(wait(git.branch, repo.root), nil, "without any commit")
  repo:commit("one")
  t.eq(wait(git.branch, repo.root), nil, "on main")
  repo:git("checkout", "-q", "-b", "topic")
  t.eq(wait(git.branch, repo.root), nil, "at main")
end)

t.test("the working tree is compared with the last commit, or with nothing before one", function ()
  local repo = repos.new()
  repo:write("a", "a\n")
  local rev = h.must(wait(git.resolve, repo.root, { kind = "working" }), "not resolved")
  t.eq(changed(repo, rev), { a = { kind = "untracked", path = "a", counts = { add = 1, del = 0 } } })
  repo:git("add", "a")
  t.eq(changed(repo, rev), { a = { kind = "changed", path = "a", counts = { add = 1, del = 0 } } })
  repo:commit("one")
  t.eq(wait(git.resolve, repo.root, { kind = "working" }), "HEAD")
end)

t.test("a directory that isn't a repository isn't taken for one without commits", function ()
  local rev, why = wait(git.resolve, "/", { kind = "working" })
  t.eq(rev, nil)
  t.ok(h.must(why, "no reason"):find("not a git repository", 1, true), why or "")
end)

t.test("a base that is gone says so", function ()
  local repo = on_a_branch()
  for _, base in ipairs({ { kind = "commit", sha = GONE }, { kind = "branch", ref = "refs/heads/gone" } }) do
    local rev, why = wait(git.resolve, repo.root, base)
    t.eq(rev, nil)
    t.ok(h.must(why, "no reason") ~= "", "no reason")
  end
end)

t.test("commits are listed newest first, a short sha resolving to the whole", function ()
  local repo = repos.new()
  local one = repo:commit("one \"x\"\tü")
  local two = repo:commit("two\n\nbody")
  local commits = h.must(wait(git.commits, repo.root), "no commits")
  t.eq(vim.tbl_map(function (commit) return commit.sha end, commits), { two, one })
  t.eq(vim.tbl_map(function (commit) return (commit.text:gsub("^%x+ ", "")) end, commits), { "two", "one \"x\"\tü" })
  t.eq(wait(git.resolve, repo.root, { kind = "commit", sha = one:sub(1, 7) }), one)
end)

t.test("a worktree's ignored files are listed in the repository it belongs to", function ()
  local repo = on_a_branch()
  local tree = repo.root .. "-tree"
  repo:git("worktree", "add", "-q", "--detach", tree)
  local expected = vim.uv.fs_realpath(repo.root .. "/.git") .. "/info/exclude"
  t.eq(wait(git.exclude_file, repo.root), expected)
  t.eq(wait(git.exclude_file, tree), expected)
end)
