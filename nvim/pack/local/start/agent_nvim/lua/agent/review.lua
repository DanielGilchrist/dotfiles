local config = require("agent.config")
local recipient = require("agent.recipient")
local ui = require("agent.ui")
local agent_session = require("agent.session")
local file_utils = require("utils.file")
local is = require("utils.is")
local path_utils = require("utils.path")
local ui_utils = require("utils.ui")
local notify = require("utils.notify").with_title("agent review")

---@class SavedComment
---@field relpath    string
---@field ft         string
---@field lnum       integer
---@field nlines     integer
---@field code       string[]
---@field text       string
---@field file_level boolean | nil

---@class ReviewComment: SavedComment
---@field id    integer
---@field bufnr integer | nil

---@class ReviewCommentItem: snacks.picker.finder.Item
---@field file    string
---@field comment ReviewComment
---@field pos     snacks.picker.Pos

---@class ReviewState
---@field base     string
---@field reviewed string[]
---@field message  string | nil
---@field comments SavedComment[]

---@class ChangedFile: snacks.picker.finder.Item
---@field file      string
---@field untracked boolean
---@field add       integer?
---@field del       integer

---@class agent.review.Active
---@field root      string
---@field base      string
---@field diff_base string
---@field changed   ChangedFile[]?
---@field message   string?
---@field reviewed  table<string, true?>
---@field comments  ReviewComment[]
---@field timers    table<integer, uv.uv_timer_t?>
---@field refresh   vim.async.Task<nil>
---@field sending   vim.async.Task<agent.Outcome ...>?

---@class AgentReview
local M = {}

---@type agent.review.Active?
local active

local ns = vim.api.nvim_create_namespace("agent_review")
local edit_ns = vim.api.nvim_create_namespace("agent_review_editing")
local active_group = vim.api.nvim_create_augroup("agent_review_active", { clear = true })

local max_counted_bytes = 1024 * 1024
local empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
local next_comment_id = 1

---@param text string
---@return string | nil
local function normalise_message(text)
  local trimmed = vim.trim(text)
  if is.not_empty(trimmed) then return trimmed end
  return nil
end

---@param text  string
---@param width integer
---@return string[]
local function wrap_text(text, width)
  width = math.max(width, 20)
  local out = {}
  for _, para in ipairs(vim.split(text, "\n", { plain = true })) do
    if is.empty(para) then
      out[#out + 1] = ""
    else
      local line = ""
      for word in para:gmatch("%S+") do
        if is.empty(line) then
          line = word
        elseif #line + 1 + #word <= width then
          line = line .. " " .. word
        else
          out[#out + 1] = line
          line = word
        end
      end
      if is.not_empty(line) then out[#out + 1] = line end
    end
  end
  return out
end

---@param dir  string
---@param args string[]
---@return string | nil
local function git(dir, args)
  local cmd = { "git", "-C", dir }
  vim.list_extend(cmd, args)
  local res = vim.system(cmd, { text = true }):wait()
  if res.code ~= 0 then return nil end
  return vim.trim(res.stdout or "")
end

---@param root string
---@return string[] remotes ordered with "origin" first
local function remotes(root)
  local out = git(root, { "remote" })
  local names = out and vim.split(out, "\n", { trimempty = true }) or {}
  table.sort(names, function (a, b)
    if a == "origin" or b == "origin" then return a == "origin" end
    return a < b
  end)
  return names
end

---@class agent.review.Refs
---@field current string?
---@field targets table<string, string>

---@param root string
---@return agent.review.Refs
local function read_refs(root)
  local out = git(root, { "for-each-ref", "--format=%(refname)\t%(symref:short)\t%(HEAD)", "refs/heads", "refs/remotes" })
  ---@type agent.review.Refs
  local refs = { targets = {} }
  for _, line in ipairs(vim.split(out or "", "\n", { trimempty = true })) do
    local name, target, head = line:match("^([^\t]+)\t?([^\t]*)\t?(.*)$")
    if name then
      refs.targets[name] = target
      if head == "*" then refs.current = name:match("^refs/heads/(.+)$") end
    end
  end
  return refs
end

---@param root         string
---@param remote_names string[]
---@param refs         agent.review.Refs
---@return string base, string label
local function fork_point(root, remote_names, refs)
  ---@type [string, string][]
  local candidates = {}
  for _, remote in ipairs(remote_names) do
    for _, name in ipairs({ "HEAD", "main", "master" }) do
      candidates[#candidates + 1] = { remote .. "/" .. name, "refs/remotes/" .. remote .. "/" .. name }
    end
  end
  for _, name in ipairs({ "main", "master" }) do
    candidates[#candidates + 1] = { name, "refs/heads/" .. name }
  end
  for _, candidate in ipairs(candidates) do
    local ref, full = candidate[1], candidate[2]
    ---@type string?
    local target = refs.targets[full]
    if target then
      local mb = git(root, { "merge-base", "HEAD", ref })
      if is.not_empty(mb) then
        return mb, is.not_empty(target) and target or ref
      end
    end
  end
  if git(root, { "rev-parse", "--verify", "--quiet", "@{upstream}" }) then
    local mb = git(root, { "merge-base", "HEAD", "@{upstream}" })
    if is.not_empty(mb) then return mb, "@{upstream}" end
  end
  return "HEAD", "HEAD"
end

---@param remote_names string[]
---@param refs         agent.review.Refs
---@return boolean
local function is_trunk(remote_names, refs)
  local branch = refs.current
  if not branch then return false end
  if branch == "main" or branch == "master" then return true end
  for _, remote in ipairs(remote_names) do
    local def = refs.targets["refs/remotes/" .. remote .. "/HEAD"]
    if is.not_empty(def) and branch == def:sub(#remote + 2) then return true end
  end
  return false
end

---@param path string
---@return integer?
local function count_lines(path)
  local stat = vim.uv.fs_stat(path)
  if stat and stat.size > max_counted_bytes then return nil end
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and #lines or 0
end

---@param root      string
---@param tracked   string
---@param untracked string
---@param numstat   string
---@return ChangedFile[]
local function parse_changed(root, tracked, untracked, numstat)
  ---@type table<string, { add: integer, del: integer } | nil>
  local stat = {}
  for _, line in ipairs(vim.split(numstat, "\n", { trimempty = true })) do
    local a, d, rel = line:match("^(%S+)\t(%S+)\t(.+)$")
    if rel then
      stat[vim.trim(rel)] = { add = math.floor(tonumber(a) or 0), del = math.floor(tonumber(d) or 0) }
    end
  end
  ---@type table<string, boolean>
  local seen = {}
  ---@type ChangedFile[]
  local items = {}
  ---@param rel          string
  ---@param is_untracked boolean
  local function add(rel, is_untracked)
    rel = vim.trim(rel)
    if is.empty(rel) or seen[rel] then return end
    seen[rel] = true
    local file = root .. "/" .. rel
    local s = stat[rel]
    ---@type integer?, integer
    local adds, dels = 0, 0
    if s then
      adds, dels = s.add, s.del
    elseif is_untracked then
      adds = count_lines(file)
    end
    items[#items + 1] = { text = rel, file = file, untracked = is_untracked, add = adds, del = dels }
  end
  for _, line in ipairs(vim.split(tracked, "\n", { trimempty = true })) do
    add(line, false)
  end
  for _, line in ipairs(vim.split(untracked, "\n", { trimempty = true })) do
    add(line, true)
  end
  return items
end

---@param task vim.async.Task<nil>
local function raise_unless_closed(task)
  task:on_complete(function (err)
    if err ~= nil and err ~= "closed" then error(task:traceback(err), 0) end
  end)
end

---@async
---@param root string
---@param args string[]
---@return vim.SystemCompleted
local function system_git(root, args)
  return vim.async.await(3, vim.system, vim.list_extend({ "git", "-C", root }, args), { text = true })
end

---@async
---@param root string
---@param args string[]
---@return string stdout
local function run_git(root, args)
  local res = system_git(root, args)
  if res.code ~= 0 then
    error(("git %s failed: %s"):format(table.concat(args, " "), vim.trim(res.stderr or "")), 0)
  end
  return res.stdout or ""
end

---@param root string
---@param base string
---@return string
local function resolve_diff_base(root, base)
  if base == "HEAD" and not git(root, { "rev-parse", "--verify", "--quiet", "HEAD" }) then return empty_tree end
  return base
end

---@async
---@param root      string
---@param diff_base string
---@return ChangedFile[]
local function list_changed(root, diff_base)
  local tracked = vim.async.run(run_git, root, { "diff", "--name-only", diff_base })
  local untracked = vim.async.run(run_git, root, { "ls-files", "--others", "--exclude-standard" })
  local numstat = vim.async.run(run_git, root, { "diff", "--numstat", "--no-renames", diff_base })
  local t, u, n = vim.async.await(tracked), vim.async.await(untracked), vim.async.await(numstat)
  vim.async.await(1, vim.schedule)
  return parse_changed(root, t, u, n)
end

---@param root      string
---@param diff_base string
---@param on_items  fun(items: ChangedFile[])
---@return vim.async.Task<nil>
local function refresh(root, diff_base, on_items)
  local task = vim.async.run(function ()
    local ok, items = vim.async.pawait(vim.async.run(list_changed, root, diff_base))
    if not ok then
      vim.async.await(1, vim.schedule)
      notify.error(tostring(items))
      return
    end
    on_items(items)
  end)
  raise_unless_closed(task)
  return task
end

---@param review agent.review.Active
---@return string
local function changed_count(review)
  return review.changed and tostring(#review.changed) or "?"
end

---@param root string
---@return string
local function state_path(root)
  return vim.fn.stdpath("data") .. "/agent_review/" .. (root:gsub("[/\\]", "%%")) .. ".json"
end

---@param value unknown
---@return string[]?
local function decode_strings(value)
  if not is.table(value) then return nil end
  local out = {}
  for index, item in ipairs(value) do
    if not is.string(item) then return nil end
    out[index] = item
  end
  return out
end

---@param value unknown
---@return SavedComment?
local function decode_comment(value)
  if not is.table(value) then return nil end
  local relpath, ft, text = value.relpath, value.ft, value.text
  local lnum, nlines, code = value.lnum, value.nlines, decode_strings(value.code)
  if not (is.string(relpath) and is.string(ft) and is.string(text)) then return nil end
  if not (is.integer(lnum) and is.integer(nlines) and code) then return nil end
  return {
    relpath = relpath,
    ft = ft,
    lnum = lnum,
    nlines = nlines,
    code = code,
    text = text,
    file_level = value.file_level == true or nil
  }
end

---@param value unknown
---@return ReviewState?
local function decode_state(value)
  if not is.table(value) then return nil end
  local base, raw_comments, raw_message = value.base, value.comments, value.message
  local reviewed = decode_strings(value.reviewed)
  if not (is.string(base) and is.table(raw_comments) and reviewed) then return nil end
  local comments = {}
  for index, raw in ipairs(raw_comments) do
    local comment = decode_comment(raw)
    if not comment then return nil end
    comments[index] = comment
  end
  return {
    base = base,
    reviewed = reviewed,
    message = is.string(raw_message) and normalise_message(raw_message) or nil,
    comments = comments
  }
end

---@param root string
---@return ReviewState?
local function read_state(root)
  local raw = file_utils.read(state_path(root))
  if not raw then return nil end
  local ok, data = pcall(vim.json.decode, raw)
  if ok then return decode_state(data) end
end

---@param root string
local function clear_state(root)
  vim.fs.rm(state_path(root), { force = true })
end

---@param buf integer
---@param s   integer
---@param e   integer
local function highlight_range(buf, s, e)
  local last = vim.api.nvim_buf_line_count(buf) - 1
  for l = s, e do
    local row = math.min(l - 1, last)
    pcall(vim.api.nvim_buf_set_extmark, buf, edit_ns, row, 0, {
      line_hl_group = config.review.editing_hl,
      priority = 20000
    })
  end
end

---@param buf integer
local function clear_highlight(buf)
  pcall(vim.api.nvim_buf_clear_namespace, buf, edit_ns, 0, -1)
end

---@param review agent.review.Active
---@return boolean
local function is_current(review)
  return active == review
end

---@param review agent.review.Active?
---@return agent.review.Active?
local function editable(review)
  if review and review.sending then
    notify.warn("review is being sent")
    return nil
  end
  return review
end

---@param buf integer
---@return string?
local function buf_path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if is.empty(name) then return nil end
  return vim.uv.fs_realpath(name) or name
end

---@param review agent.review.Active
---@param c      SavedComment
---@return string
local function comment_file(review, c)
  return review.root .. "/" .. c.relpath
end

---@param saved  SavedComment
---@param bufnr? integer
---@return ReviewComment
local function new_comment(saved, bufnr)
  local id = next_comment_id
  next_comment_id = id + 1
  return {
    id = id,
    bufnr = bufnr,
    relpath = saved.relpath,
    ft = saved.ft,
    lnum = saved.lnum,
    nlines = saved.nlines,
    code = saved.code,
    text = saved.text,
    file_level = saved.file_level
  }
end

---@param c ReviewComment
---@return integer | nil row zero-based
local function extmark_row(c)
  if not (c.bufnr and vim.api.nvim_buf_is_valid(c.bufnr)) then return nil end
  return vim.api.nvim_buf_get_extmark_by_id(c.bufnr, ns, c.id, {})[1]
end

---@param c ReviewComment
---@return integer
local function current_lnum(c)
  local row = extmark_row(c)
  if row then return row + 1 end
  return c.lnum
end

---@param relpath string
---@return string
local function whole_file(relpath)
  return relpath .. " (whole file)"
end

---@param relpath string
---@param s       integer
---@param e       integer
---@return string
local function location(relpath, s, e)
  return e > s and ("%s:%d-%d"):format(relpath, s, e) or ("%s:%d"):format(relpath, s)
end

---@param c ReviewComment
---@return string
local function comment_location(c)
  if c.file_level then return whole_file(c.relpath) end
  local ln = current_lnum(c)
  return location(c.relpath, ln, ln + c.nlines - 1)
end

---@param c ReviewComment
---@return string[]
local function comment_body(c)
  local lines = {}
  if not c.file_level then
    lines[#lines + 1] = "```" .. c.ft
    vim.list_extend(lines, c.code)
    lines[#lines + 1] = "```"
    lines[#lines + 1] = ""
  end
  return vim.list_extend(lines, vim.split(c.text, "\n", { plain = true }))
end

---@param c ReviewComment
local function render(c)
  if not (c.bufnr and vim.api.nvim_buf_is_valid(c.bufnr)) then return end
  c.lnum = current_lnum(c)

  local cfg = config.review
  local prefix = "  " .. cfg.icon .. " "
  local indent = "    "

  local win = vim.fn.bufwinid(c.bufnr)
  local width = vim.o.columns
  if win ~= -1 then
    local info = vim.fn.getwininfo(win)[1]
    if info then width = info.width - (info.textoff or 0) end
  end
  local avail = math.max(width - #indent - 2, 20)

  local body = c.file_level and ("(file) " .. c.text) or c.text
  ---@type [string, string][][]
  local virt = {}
  for i, line in ipairs(wrap_text(body, avail)) do
    virt[#virt + 1] = { { (i == 1 and prefix or indent) .. line, cfg.virt_hl } }
  end

  if c.file_level then
    vim.api.nvim_buf_set_extmark(c.bufnr, ns, 0, 0, {
      id = c.id,
      sign_text = cfg.sign,
      sign_hl_group = cfg.sign_hl,
      virt_lines = virt,
      virt_lines_above = true
    })
    return
  end

  local last = vim.api.nvim_buf_line_count(c.bufnr) - 1
  local row = math.min(c.lnum - 1, last)
  vim.api.nvim_buf_set_extmark(c.bufnr, ns, row, 0, {
    id = c.id,
    sign_text = cfg.sign,
    sign_hl_group = cfg.sign_hl,
    virt_lines = virt,
    virt_lines_above = false,
    end_row = math.min(c.lnum - 1 + (c.nlines - 1), last),
    hl_group = cfg.range_hl
  })
end

---@param c ReviewComment
local function forget(c)
  if c.bufnr and vim.api.nvim_buf_is_valid(c.bufnr) then
    vim.api.nvim_buf_del_extmark(c.bufnr, ns, c.id)
  end
end

---@param review agent.review.Active
---@param buf    integer
local function watch(review, buf)
  local timer = assert(vim.uv.new_timer())
  review.timers[buf] = timer
  local running, pending = false, false

  local function run()
    if timer:is_closing() then return end
    if running then
      pending = true
      return
    end
    running = true
    require("unified.utils.async").run(function ()
      pcall(require("unified.git").show_git_diff_against_commit, review.base, buf)
      running = false
      if pending then
        pending = false
        run()
      end
    end)
  end

  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave", "BufWritePost", "FileChangedShellPost" }, {
    group = active_group,
    buffer = buf,
    callback = function ()
      timer:start(300, 0, vim.schedule_wrap(run))
    end
  })
end

---@param review agent.review.Active
---@param buf    integer
local function ensure_diff(review, buf)
  if review.timers[buf] or is.not_empty(vim.bo[buf].buftype) then return end
  local file = buf_path(buf)
  if not (file and vim.fs.relpath(review.root, file)) then return end
  local ok, shown = pcall(require("unified.diff").show, review.base, buf)
  if not (ok and shown) then return end
  watch(review, buf)
end

---@param review agent.review.Active
---@param file   string
---@param pos?   snacks.picker.Pos
local function open_in_diff(review, file, pos)
  if not is_current(review) then return end
  vim.cmd("edit " .. vim.fn.fnameescape(file))
  ensure_diff(review, vim.api.nvim_get_current_buf())
  if pos then pcall(vim.api.nvim_win_set_cursor, 0, pos) end
end

---@param review agent.review.Active
local function start_tracking(review)
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = active_group,
    callback = function (args)
      local file = buf_path(args.buf)
      if not file then return end
      ensure_diff(review, args.buf)
      for _, c in ipairs(review.comments) do
        if comment_file(review, c) == file and not (c.bufnr == args.buf and extmark_row(c)) then
          c.bufnr = args.buf
          render(c)
        end
      end
    end
  })
  vim.api.nvim_create_autocmd("BufUnload", {
    group = active_group,
    callback = function (args)
      for _, c in ipairs(review.comments) do
        if c.bufnr == args.buf then c.lnum = current_lnum(c) end
      end
    end
  })
end

---@param review agent.review.Active
local function close(review)
  review.refresh:close()
  for _, timer in pairs(review.timers) do
    timer:close()
  end
  vim.api.nvim_clear_autocmds({ group = active_group })
  vim.cmd("Unified reset")
  for _, c in ipairs(review.comments) do
    forget(c)
  end
end

---@param review agent.review.Active
local function finish(review)
  close(review)
  clear_state(review.root)
  active = nil
  notify.info("review ended")
end

---@param root  string
---@param saved ReviewState
---@return agent.review.Active
local function begin(root, saved)
  if active then close(active) end
  ---@type table<string, true?>
  local reviewed = {}
  for _, rel in ipairs(saved.reviewed) do
    reviewed[root .. "/" .. rel] = true
  end
  ---@type ReviewComment[]
  local comments = {}
  for _, s in ipairs(saved.comments) do
    comments[#comments + 1] = new_comment(s)
  end
  local diff_base = resolve_diff_base(root, saved.base)
  ---@type agent.review.Active
  local review
  review = {
    root = root,
    base = saved.base,
    diff_base = diff_base,
    message = saved.message,
    reviewed = reviewed,
    comments = comments,
    timers = {},
    refresh = refresh(root, diff_base, function (items) review.changed = items end)
  }
  active = review
  start_tracking(review)
  vim.cmd("Unified " .. review.base)
  ensure_diff(review, vim.api.nvim_get_current_buf())
  for _, c in ipairs(review.comments) do
    local b = vim.fn.bufnr(comment_file(review, c))
    if b ~= -1 and vim.api.nvim_buf_is_loaded(b) then
      c.bufnr = b
      ensure_diff(review, b)
      render(c)
    end
  end
  return review
end

---@param root  string
---@param base  string
---@param label string
local function open_review(root, base, label)
  begin(root, { base = base, reviewed = {}, comments = {} })
  notify.info(("reviewing vs %s (%s)"):format(label, base:sub(1, 8)))
end

---@param root  string
---@param saved ReviewState
local function resume(root, saved)
  local review = begin(root, saved)
  notify.info(("resumed review (%d comment(s))"):format(#review.comments))
end

---@return agent.review.Active?
local function require_review()
  local review = active
  if not review then notify.warn("no active review (start one with <leader>arr)") end
  return review
end

---@return string
function M.status()
  local review = active
  if not review then return "" end
  local s = ("review %d/%s"):format(vim.tbl_count(review.reviewed), changed_count(review))
  if #review.comments > 0 then s = s .. (" · %d✎"):format(#review.comments) end
  return s
end

function M.next_hunk()
  if active then require("unified.navigation").next_hunk() end
end

function M.prev_hunk()
  if active then require("unified.navigation").previous_hunk() end
end

---@param root string
---@param cb   fun(sha: string)
local function pick_commit(root, cb)
  local log = git(root, { "log", "--oneline", "-n", "100", "--no-decorate" }) or ""
  ---@type { text: string, sha: string } []
  local items = {}
  for _, line in ipairs(vim.split(log, "\n", { trimempty = true })) do
    local sha = line:match("^(%S+)")
    if sha then
      items[#items + 1] = { text = line, sha = sha }
    end
  end
  if #items == 0 then
    notify.info("no commits to pick")
    return
  end

  Snacks.picker.pick({
    source = "agent_review_commits",
    title = "review since commit",
    items = items,
    format = function (item) return { { item.text } } end,
    preview = function (ctx)
      Snacks.picker.preview.cmd({ "git", "-C", root, "show", "--stat", ctx.item.sha }, ctx, { ft = "git" })
    end,
    confirm = function (picker, item)
      picker:close()
      if item then vim.schedule(function() cb(item.sha) end) end
    end
  })
end

---@param root string
local function pick_mode(root)
  local head = git(root, { "rev-parse", "HEAD" })
  local remote_names, refs = remotes(root), read_refs(root)
  local fork, fork_label = fork_point(root, remote_names, refs)
  local has_branch = not is_trunk(remote_names, refs) and fork ~= "HEAD" and fork ~= head

  local working = {
    text = "Working tree (uncommitted changes)",
    run = function () open_review(root, "HEAD", "working tree") end
  }
  local branch = has_branch
    and {
      text = ("Branch (all commits since %s)"):format(fork_label),
      run = function () open_review(root, fork, fork_label) end
    } or nil
  local commit = {
    text = "Since a commit…",
    run = function () pick_commit(root, function (sha) open_review(root, sha, sha:sub(1, 8)) end) end
  }

  ---@type { text: string, run: fun() } []
  local options
  if branch and config.review.base ~= "head" then
    options = { branch, working, commit }
  else
    options = { working }
    if branch then table.insert(options, branch) end
    table.insert(options, commit)
  end

  vim.ui.select(
    options,
    {
      prompt = "Review mode:",
      format_item = function (item) return item.text end
    },
    function (choice)
      if choice then choice.run() end
    end
  )
end

function M.start()
  local current = active
  if current then
    if not editable(current) then return end
    if #current.comments > 0 then
      ui_utils.confirm(("Exit review? %d pending comment(s) will be discarded."):format(#current.comments), function (choice)
        if choice == "Ok" and is_current(current) then finish(current) end
      end)
    else
      finish(current)
    end
    return
  end

  local root = agent_session.repo_root(vim.api.nvim_buf_get_name(0))
  if not root then
    notify.warn("not in a git repo")
    return
  end

  local saved = read_state(root)
  if saved then
    vim.ui.select(
      { "resume", "start fresh" },
      {
        prompt = ("Resume review? %d comment(s), %d file(s) marked"):format(#saved.comments, #saved.reviewed)
      },
      function (choice)
        if choice == "resume" then
          resume(root, saved)
        elseif choice == "start fresh" then
          clear_state(root)
          pick_mode(root)
        end
      end
    )
    return
  end

  pick_mode(root)
end

---@param reviewed table<string, true?>
---@param items    ChangedFile[]
---@return ChangedFile[]
local function unreviewed_first(reviewed, items)
  local ordered = {}
  for _, it in ipairs(items) do
    if not reviewed[it.file] then ordered[#ordered + 1] = it end
  end
  for _, it in ipairs(items) do
    if reviewed[it.file] then ordered[#ordered + 1] = it end
  end
  return ordered
end

---@param base  string
---@param items ChangedFile[]
---@return string
local function changed_title(base, items)
  local adds, dels = 0, 0
  for _, it in ipairs(items) do
    adds, dels = adds + (it.add or 0), dels + it.del
  end
  return ("changed vs %s   +%d -%d"):format(base:sub(1, 8), adds, dels)
end

---@param review agent.review.Active
---@param items  ChangedFile[]
---@return snacks.Picker
local function pick_changed(review, items)
  local root, diff_base, reviewed = review.root, review.diff_base, review.reviewed
  return Snacks.picker.pick({
    source = "agent_review_files",
    title = changed_title(review.base, items),
    finder = function () return unreviewed_first(reviewed, review.changed or items) end,
    format = function (item)
      local segs = reviewed[item.file] and { { "✓ ", "DiagnosticOk" }, { item.text, "Comment" } }
        or { { "  " }, { item.text, "SnacksPickerFile" } }
      if item.add then
        segs[#segs + 1] = { "  +" .. item.add, "Added" }
        segs[#segs + 1] = { " -" .. item.del, "Removed" }
      end
      return segs
    end,
    preview = function (ctx)
      local cmd
      if ctx.item.untracked then
        cmd = {
          "sh", "-c",
          ("git -C %s diff --no-index -- /dev/null %s || true"):format(
            vim.fn.shellescape(root), vim.fn.shellescape(ctx.item.text)
          )
        }
      else
        cmd = { "git", "-C", root, "diff", diff_base, "--", ctx.item.text }
      end
      Snacks.picker.preview.cmd(cmd, ctx, { ft = "diff" })
    end,
    confirm = function (picker, item)
      ---@cast item ChangedFile?
      picker:close()
      if item then vim.schedule(function() open_in_diff(review, item.file) end) end
    end,
    actions = {
      agent_toggle_reviewed = function (picker, item)
        if not item then return end
        local now = not reviewed[item.file]
        reviewed[item.file] = now or nil
        picker:refresh()
        if now then picker.list:move(1) end
      end
    },
    win = {
      input = { keys = { ["<a-m>"] = { "agent_toggle_reviewed", mode = { "i", "n" } } } },
      list = { keys = { ["m"] = "agent_toggle_reviewed" } }
    }
  })
end

function M.changed_files()
  local review = require_review()
  if not review then return end
  local function no_changes() notify.info("no changes vs " .. review.base:sub(1, 8)) end

  local cached = review.changed
  local picker = cached and #cached > 0 and pick_changed(review, cached) or nil
  if cached and not picker then no_changes() end
  review.refresh:close()
  review.refresh = refresh(review.root, review.diff_base, function (items)
    review.changed = items
    if picker then
      if not picker.closed then
        picker.title = changed_title(review.base, items)
        picker:update_titles()
        picker:refresh()
      end
    elseif #items > 0 then
      pick_changed(review, items)
    elseif not cached then
      no_changes()
    end
  end)
end

function M.toggle_reviewed()
  local review = require_review()
  if not review then return end
  local file = buf_path(0)
  if not file or is.not_empty(vim.bo.buftype) then
    notify.warn("not a reviewable file")
    return
  end
  local reviewed = review.reviewed
  reviewed[file] = (not reviewed[file]) or nil

  local rel = vim.fs.relpath(review.root, file) or path_utils.basename(file)
  notify.info(("%s %s (%d/%s reviewed)"):format(
    reviewed[file] and "✓ marked" or "○ unmarked", rel, vim.tbl_count(reviewed), changed_count(review)
  ))
end

---@return integer s, integer e
local function target_range()
  local mode = vim.fn.mode()
  if mode:match("^[vV\022]") then
    local a, b = vim.fn.line("v"), vim.fn.line(".")
    local s, e = math.min(a, b), math.max(a, b)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
    return s, e
  end
  local l = vim.fn.line(".")
  return l, l
end

---@param opts? { range?:[integer, integer], file_level?: boolean }
function M.add_comment(opts)
  local review = editable(require_review())
  if not review then return end
  opts = opts or {}
  local buf = vim.api.nvim_get_current_buf()
  if is.not_empty(vim.bo[buf].buftype) then
    notify.warn("can only comment on file buffers")
    return
  end
  local file = buf_path(buf)
  if not file then
    notify.warn("buffer has no file path")
    return
  end
  local relpath = vim.fs.relpath(review.root, file)
  if not relpath then
    notify.warn("file is outside the reviewed repo")
    return
  end

  local file_level = opts.file_level == true
  local s, e = 1, 1
  ---@type string[]
  local code = {}
  local loc = whole_file(relpath)
  if not file_level then
    if opts.range then
      s, e = math.min(opts.range[1], opts.range[2]), math.max(opts.range[1], opts.range[2])
    else
      s, e = target_range()
    end
    if vim.bo[buf].modified then vim.cmd("silent! update") end
    code = vim.api.nvim_buf_get_lines(buf, s - 1, e, false)
    loc = location(relpath, s, e)
    highlight_range(buf, s, e)
  end

  local ft = vim.bo[buf].filetype
  ui.new_prompt(function (text)
    text = vim.trim(text)
    if is.empty(text) or not (is_current(review) and editable(review)) then return end
    local c = new_comment({
      relpath = relpath,
      ft = ft,
      lnum = s,
      nlines = e - s + 1,
      code = code,
      text = text,
      file_level = file_level or nil
    }, buf)
    review.comments[#review.comments + 1] = c
    render(c)
    notify.info(("comment added (%d pending)"):format(#review.comments))
  end,
    {
      title = (" review: %s   (<C-s> submit, q cancel) "):format(loc),
      split = true,
      on_close = function () if not file_level then clear_highlight(buf) end end
    })
end

function M.add_file_comment()
  M.add_comment({ file_level = true })
end

function M.set_message()
  local review = editable(require_review())
  if not review then return end
  ui.new_prompt(function (text)
    if not (is_current(review) and editable(review)) then return end
    review.message = normalise_message(text)
    notify.info(review.message and "review message set" or "review message cleared")
  end,
    {
      title = " review message   (<C-s> save, q cancel) ",
      initial = review.message or "",
      split = true
    })
end

---@param review agent.review.Active
---@return ReviewComment? comment, integer? index
local function comment_at_cursor(review)
  local buf = vim.api.nvim_get_current_buf()
  local line = vim.fn.line(".")
  for i, c in ipairs(review.comments) do
    if c.bufnr == buf then
      local s = current_lnum(c)
      if line >= s and line <= s + c.nlines - 1 then return c, i end
    end
  end
  notify.info("no comment under cursor")
  return nil
end

function M.remove_at_cursor()
  local review = editable(require_review())
  if not review then return end
  local c, i = comment_at_cursor(review)
  if not (c and i) then return end
  forget(c)
  table.remove(review.comments, i)
  notify.info(("comment removed (%d pending)"):format(#review.comments))
end

function M.edit_comment()
  local review = editable(require_review())
  if not review then return end
  local c = comment_at_cursor(review)
  if not c then return end
  local buf = vim.api.nvim_get_current_buf()
  local s = current_lnum(c)
  highlight_range(buf, s, s + c.nlines - 1)
  ui.new_prompt(function (text)
    text = vim.trim(text)
    if is.empty(text) or not (is_current(review) and editable(review)) then return end
    c.text = text
    render(c)
    notify.info("comment updated")
  end,
    {
      title = (" edit comment: %s   (<C-s> save, q cancel) "):format(c.relpath),
      initial = c.text,
      split = true,
      on_close = function () clear_highlight(buf) end
    })
end

function M.list()
  local review = require_review()
  if not review then return end
  local comments = review.comments
  if #comments == 0 then
    notify.info("no pending comments")
    return
  end

  ---@type ReviewCommentItem[]
  local items = {}
  for _, c in ipairs(comments) do
    local first = vim.split(c.text, "\n", { plain = true })[1]
    items[#items + 1] = {
      text = comment_location(c) .. "  " .. first,
      file = comment_file(review, c),
      pos = { current_lnum(c), 0 },
      comment = c
    }
  end

  Snacks.picker.pick({
    source = "agent_review_comments",
    title = ("review comments (%d)"):format(#comments),
    items = items,
    format = function (item) return { { item.text } } end,
    preview = function (ctx)
      local c = ctx.item.comment
      local lines = { "# " .. comment_location(c), "" }
      ctx.preview:set_lines(vim.list_extend(lines, comment_body(c)))
      ctx.preview:set_title(c.relpath)
    end,
    confirm = function (picker, item)
      ---@cast item ReviewCommentItem?
      picker:close()
      if item then
        vim.schedule(function () open_in_diff(review, item.file, item.pos) end)
      end
    end
  })
end

local REVIEW_HEADING = "# Review comments"

---@param review agent.review.Active
---@return string
local function build_markdown(review)
  local out = { REVIEW_HEADING, "" }
  if review.message then
    out[#out + 1] = "## Overview"
    out[#out + 1] = ""
    vim.list_extend(out, vim.split(review.message, "\n", { plain = true }))
    out[#out + 1] = ""
  end
  out[#out + 1] = "Notes on your recent changes. Please work through each one."
  out[#out + 1] = ""
  for i, c in ipairs(review.comments) do
    out[#out + 1] = ("## %d. %s"):format(i, comment_location(c))
    out[#out + 1] = ""
    vim.list_extend(out, comment_body(c))
    out[#out + 1] = ""
  end
  return table.concat(out, "\n")
end

---@param root  string
---@param entry string
local function add_local_exclude(root, entry)
  local rel = git(root, { "rev-parse", "--git-path", "info/exclude" })
  if not rel then return end
  local path = vim.fs.abspath(rel, { cwd = root })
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
  return first == REVIEW_HEADING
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

---@param review agent.review.Active
---@param to     string
local function deliver(review, to)
  local text = build_markdown(review)
  ---@type string?
  local path
  if config.review.delivery == "file" then
    path = write_review_file(review.root, text)
    if not path then return end
    text = ("Read `%s`. It lists my review comments on your recent changes. Work through each one, then delete the file."):format(path)
  end

  local sent = ("sent %d comment(s) to %s"):format(#review.comments, to)
  local task = vim.async.run(recipient.send, to, text, "The review is kept, <leader>ars sends it again")
  review.sending = task
  task:on_complete(function (err, outcome)
    review.sending = nil
    if path and outcome == "refused" then vim.fs.rm(path, { force = true }) end
    if err ~= nil then error(task:traceback(err), 0) end
    if outcome ~= "sent" then return end
    notify.info(sent)
    if is_current(review) then finish(review) end
  end)
end

---@param review agent.review.Active
---@param to     string
local function preview_send(review, to)
  ---@type string[][]
  local pages = {}
  if review.message then
    local lines = { "# Overview message", "" }
    vim.list_extend(lines, vim.split(review.message, "\n", { plain = true }))
    pages[#pages + 1] = lines
  end
  for _, c in ipairs(review.comments) do
    pages[#pages + 1] = vim.list_extend({ "## " .. comment_location(c), "" }, comment_body(c))
  end
  local total = #pages
  if total == 0 then return end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].bufhidden = "wipe"

  local width = math.floor(vim.o.columns * 0.7)
  local height = math.floor(vim.o.lines * 0.6)
  ---@param title string
  ---@return vim.api.keyset.win_config
  local function float_cfg(title)
    return {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((vim.o.lines - height) / 2),
      col = math.floor((vim.o.columns - width) / 2),
      style = "minimal",
      border = "rounded",
      title = title,
      title_pos = "center"
    }
  end

  local idx = 1
  ---@type integer | nil
  local win = vim.api.nvim_open_win(buf, true, float_cfg(""))
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].breakindent = true

  local function show_page()
    local page = assert(pages[idx], "review page out of range")
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, page)
    vim.bo[buf].modifiable = false
    if win and vim.api.nvim_win_is_valid(win) then
      pcall(
        vim.api.nvim_win_set_config, win,
        float_cfg((" review %d/%d: ]/[ nav, <C-s> send all to %s, q cancel "):format(idx, total, to))
      )
      pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
    end
  end

  local function close_preview()
    if win and vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
    win = nil
  end
  local function send()
    close_preview()
    if is_current(review) and editable(review) then deliver(review, to) end
  end
  ---@param delta integer
  local function nav(delta)
    idx = ((idx - 1 + delta) % total) + 1
    show_page()
  end

  local kopts = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set("n", "]", function () nav(1) end, kopts)
  vim.keymap.set("n", "[", function () nav(-1) end, kopts)
  vim.keymap.set("n", "<Tab>", function () nav(1) end, kopts)
  vim.keymap.set("n", "<S-Tab>", function () nav(-1) end, kopts)
  vim.keymap.set("n", "<C-s>", send, kopts)
  vim.keymap.set("n", "q", close_preview, kopts)
  vim.keymap.set("n", "<Esc>", close_preview, kopts)

  show_page()
end

function M.submit()
  local review = editable(require_review())
  if not review then return end
  if #review.comments == 0 and not review.message then
    notify.warn("nothing to send (no comments or message)")
    return
  end
  recipient.for_review(review.root, function (to)
    if is_current(review) and editable(review) then preview_send(review, to) end
  end)
end

---@param review agent.review.Active
local function save_state(review)
  ---@type string[]
  local reviewed = {}
  for file in pairs(review.reviewed) do
    local rel = vim.fs.relpath(review.root, file)
    if rel then reviewed[#reviewed + 1] = rel end
  end
  ---@type SavedComment[]
  local comments = {}
  for _, c in ipairs(review.comments) do
    comments[#comments + 1] = {
      relpath = c.relpath,
      ft = c.ft,
      lnum = current_lnum(c),
      nlines = c.nlines,
      code = c.code,
      text = c.text,
      file_level = c.file_level
    }
  end
  local path = state_path(review.root)
  vim.fs.mkdir(vim.fs.dirname(path), { parents = true })
  file_utils.write(
    path,
    vim.json.encode({
      base = review.base,
      reviewed = reviewed,
      comments = comments,
      message = review.message
    })
  )
end

function M.reset()
  local review = editable(require_review())
  if review then finish(review) end
end

local aug = vim.api.nvim_create_augroup("agent_review", { clear = true })
vim.api.nvim_create_autocmd("VimLeavePre", {
  group = aug,
  callback = function ()
    if active then save_state(active) end
  end
})

return M
