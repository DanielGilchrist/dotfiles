local config = require("agent.config")
local recipient = require("agent.recipient")
local delivery = require("agent.review.delivery")
local format = require("agent.review.format")
local git = require("agent.review.git")
local store = require("agent.review.store")
local ui = require("agent.ui")
local agent_session = require("agent.session")
local buf_utils = require("utils.buf")
local is = require("utils.is")
local ui_utils = require("utils.ui")
local notify = require("utils.notify").with_title("agent review")

---@class agent.review.Placed
---@field id    integer Its extmark, wherever it is shown
---@field bufnr integer?
---@field saved agent.review.Comment

---@class agent.review.CommentItem: snacks.picker.finder.Item
---@field file    string
---@field comment agent.review.Placed
---@field pos     snacks.picker.Pos

---@class agent.review.FileItem: snacks.picker.finder.Item
---@field file    string
---@field changed agent.review.Changed | agent.review.Renamed | agent.review.Untracked

---@class agent.review.Active
---@field root     string
---@field base     agent.review.WorkingTree | agent.review.Branch | agent.review.Commit
---@field rev      string What `base` was when git was last asked
---@field changed  (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]?
---@field message  string?
---@field reviewed table<string, true?> By path relative to `root`
---@field comments agent.review.Placed[]
---@field timers   table<integer, uv.uv_timer_t?>
---@field refresh  vim.async.Task<nil>
---@field sending  vim.async.Task<agent.Outcome? ...>?

---@class AgentReview
local M = {}

---@type agent.review.Active?
local active

local ns = vim.api.nvim_create_namespace("agent_review")
local edit_ns = vim.api.nvim_create_namespace("agent_review_editing")
local active_group = vim.api.nvim_create_augroup("agent_review_active", { clear = true })

local next_comment_id = 1

--- Runs `fn` to its end while the editor waits.
---@generic T, R
---@param fn  async fun(...: T...): R...
---@param ... T...
---@return R...
local function wait(fn, ...)
  return vim.async.run(fn, ...):wait()
end

---@param review agent.review.Active
---@return string
local function short_rev(review)
  return review.base.kind == "working" and "HEAD" or review.rev:sub(1, 8)
end

--- How many of the changed files are reviewed, or of any while those aren't known.
---@param review agent.review.Active
---@return string
local function progress(review)
  if not review.changed then return vim.tbl_count(review.reviewed) .. "/?" end
  local done = 0
  for _, file in ipairs(review.changed) do
    if review.reviewed[file.path] then done = done + 1 end
  end
  return ("%d/%d"):format(done, #review.changed)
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

---@param c agent.review.Placed
---@return integer? row zero-based
local function extmark_row(c)
  if not (c.bufnr and vim.api.nvim_buf_is_valid(c.bufnr)) then return nil end
  return vim.api.nvim_buf_get_extmark_by_id(c.bufnr, ns, c.id, {})[1]
end

--- The comment, at the lines its mark is on now.
---@param c agent.review.Placed
---@return agent.review.Comment
local function current(c)
  local saved, row = c.saved, extmark_row(c)
  local anchor = saved.anchor
  if not row or anchor.kind == "file" then return saved end
  return {
    path = saved.path,
    ft = saved.ft,
    text = saved.text,
    anchor = { kind = "lines", lnum = row + 1, code = anchor.code }
  }
end

--- The comment, at its lines in the file. Unsaved changes may have moved its
--- mark, and may yet be thrown away.
---@param c agent.review.Placed
---@return agent.review.Comment
local function on_disk(c)
  local buf = c.bufnr
  if buf and vim.api.nvim_buf_is_valid(buf) and not vim.bo[buf].modified then c.saved = current(c) end
  return c.saved
end

---@param c agent.review.Placed
---@return integer first, integer last
local function lines_of(c)
  local anchor = current(c).anchor
  if anchor.kind == "lines" then return anchor.lnum, anchor.lnum + math.max(#anchor.code, 1) - 1 end
  local line = (extmark_row(c) or 0) + 1
  return line, line
end

---@param review agent.review.Active
---@param place  fun(c: agent.review.Placed): agent.review.Comment
---@return agent.review.Saved
local function snapshot(review, place)
  local reviewed = vim.tbl_keys(review.reviewed)
  table.sort(reviewed)
  return {
    base = review.base,
    reviewed = reviewed,
    comments = vim.tbl_map(place, review.comments),
    message = review.message
  }
end

---@param review agent.review.Active
local function save(review)
  local saved, why = store.write(review.root, snapshot(review, on_disk))
  if not saved then notify.error("couldn't save the review: " .. why) end
end

---@param c agent.review.Placed
local function render(c)
  if not (c.bufnr and vim.api.nvim_buf_is_valid(c.bufnr)) then return end
  local cfg = config.review
  local prefix = "  " .. cfg.icon .. " "
  local indent = "    "

  local win = vim.fn.bufwinid(c.bufnr)
  local width = vim.o.columns
  if win ~= -1 then
    local info = vim.fn.getwininfo(win)[1]
    if info then width = info.width - (info.textoff or 0) end
  end

  local whole_file = c.saved.anchor.kind == "file"
  local text = whole_file and ("(file) " .. c.saved.text) or c.saved.text
  ---@type [string, string][][]
  local virt = {}
  for i, line in ipairs(format.wrap(text, width - #indent - 2)) do
    virt[#virt + 1] = { { (i == 1 and prefix or indent) .. line, cfg.virt_hl } }
  end

  ---@type vim.api.keyset.set_extmark
  local mark = {
    id = c.id,
    sign_text = cfg.sign,
    sign_hl_group = cfg.sign_hl,
    virt_lines = virt,
    virt_lines_above = whole_file
  }
  local row = 0
  if not whole_file then
    local first, stop = lines_of(c)
    local last = vim.api.nvim_buf_line_count(c.bufnr) - 1
    row = math.min(first - 1, last)
    mark.end_row = math.min(stop - 1, last)
    mark.hl_group = cfg.range_hl
  end
  vim.api.nvim_buf_set_extmark(c.bufnr, ns, row, 0, mark)
end

---@param c agent.review.Placed
local function forget(c)
  if c.bufnr and vim.api.nvim_buf_is_valid(c.bufnr) then
    vim.api.nvim_buf_del_extmark(c.bufnr, ns, c.id)
  end
end

---@param saved agent.review.Comment
---@return agent.review.Placed
local function placed(saved)
  local id = next_comment_id
  next_comment_id = id + 1
  return { id = id, saved = saved }
end

--- Shows the comments on the file in `buf`.
---@param review agent.review.Active
---@param buf    integer
---@return boolean whether it has any
local function show_comments(review, buf)
  local file, any = buf_utils.file_path(buf), false
  for _, c in ipairs(review.comments) do
    if review.root .. "/" .. c.saved.path == file then
      any = true
      if not (c.bufnr == buf and extmark_row(c)) then
        c.bufnr = buf
        render(c)
      end
    end
  end
  return any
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
      pcall(require("unified.git").show_git_diff_against_commit, review.rev, buf)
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
  if review.timers[buf] then return end
  local file = buf_utils.file_path(buf)
  if not (file and vim.fs.relpath(review.root, file)) then return end
  local ok, shown = pcall(require("unified.diff").show, review.rev, buf)
  if not (ok and shown) then return end
  watch(review, buf)
end

---@param review agent.review.Active
---@param file   string
---@param pos?   snacks.picker.Pos
local function open_in_diff(review, file, pos)
  if not is_current(review) then return end
  vim.cmd.edit({ args = { file }, magic = { file = false, bar = false } })
  ensure_diff(review, vim.api.nvim_get_current_buf())
  if pos then pcall(vim.api.nvim_win_set_cursor, 0, pos) end
end

---@param review agent.review.Active
local function start_tracking(review)
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = active_group,
    callback = function (args)
      ensure_diff(review, args.buf)
      show_comments(review, args.buf)
    end
  })
  vim.api.nvim_create_autocmd("BufReadPost", {
    group = active_group,
    callback = function (args)
      for _, c in ipairs(review.comments) do
        if c.bufnr == args.buf then forget(c) end
      end
      show_comments(review, args.buf)
    end
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = active_group,
    callback = function (args)
      for _, c in ipairs(review.comments) do
        if c.bufnr == args.buf then
          save(review)
          return
        end
      end
    end
  })
end

--- Compares the buffers with what the base is now, after it moved.
---@param review agent.review.Active
local function repaint(review)
  require("unified.state").set_commit_base(review.rev)
  for buf in pairs(review.timers) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_exec_autocmds("TextChanged", { group = active_group, buffer = buf })
    end
  end
end

---@param review agent.review.Active
---@param rev    string
---@param files  (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]
local function update(review, rev, files)
  review.changed = files
  if rev == review.rev then return end
  review.rev = rev
  repaint(review)
end

---@param root     string
---@param base     agent.review.WorkingTree | agent.review.Branch | agent.review.Commit
---@param on_files fun(rev: string, files: (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[])
---@return vim.async.Task<nil>
local function refresh(root, base, on_files)
  local task = vim.async.run(function ()
    local rev, unresolved = git.resolve(root, base)
    if not rev then
      notify.error(("can't compare with %s: %s"):format(git.label(base), unresolved))
      return
    end
    local files, why = git.changed(root, rev)
    if not files then
      notify.error("can't list the changed files: " .. why)
      return
    end
    on_files(rev, files)
  end)
  task:on_complete(function (err)
    if err ~= nil and err ~= "closed" then error(task:traceback(err), 0) end
  end)
  return task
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
  active = nil
  local cleared, kept = store.clear(review.root)
  if not cleared then
    notify.error("couldn't delete the saved review: " .. kept)
  elseif kept then
    notify.warn("a review of this repo saved by an older version is kept in\n" .. kept)
  end
  notify.info("review ended")
end

---@param root  string
---@param rev   string
---@param saved agent.review.Saved
---@return agent.review.Active
local function begin(root, rev, saved)
  if active then close(active) end
  ---@type table<string, true?>
  local reviewed = {}
  for _, path in ipairs(saved.reviewed) do reviewed[path] = true end
  ---@type agent.review.Active
  local review
  review = {
    root = root,
    base = saved.base,
    rev = rev,
    message = saved.message,
    reviewed = reviewed,
    comments = vim.tbl_map(placed, saved.comments),
    timers = {},
    refresh = refresh(root, saved.base, function (now, files) update(review, now, files) end)
  }
  active = review
  save(review)
  start_tracking(review)
  vim.cmd("Unified " .. rev)
  ensure_diff(review, vim.api.nvim_get_current_buf())
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and show_comments(review, buf) then ensure_diff(review, buf) end
  end
  return review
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
  local s = "review " .. progress(review)
  if #review.comments > 0 then s = s .. (" · %d✎"):format(#review.comments) end
  return s
end

function M.next_hunk()
  if active then require("unified.navigation").next_hunk() end
end

function M.prev_hunk()
  if active then require("unified.navigation").previous_hunk() end
end

---@param root    string
---@param on_pick fun(base: agent.review.Commit)
local function pick_commit(root, on_pick)
  local commits, why = wait(git.commits, root)
  if not commits then
    notify.warn("no commits to pick: " .. why)
    return
  end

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
      if item then vim.schedule(function () on_pick({ kind = "commit", sha = item.sha }) end) end
    end
  })
end

---@param root    string
---@param on_pick fun(base: agent.review.WorkingTree | agent.review.Branch | agent.review.Commit)
local function pick_base(root, on_pick)
  local branch = wait(git.branch, root)
  local options = {
    { text = "Working tree (uncommitted changes)", run = function () on_pick({ kind = "working" }) end },
    { text = "Since a commit…", run = function () pick_commit(root, on_pick) end }
  }
  if branch then
    table.insert(options, config.review.base == "head" and 2 or 1, {
      text = ("Branch (all commits since %s)"):format(git.label(branch)),
      run = function () on_pick(branch) end
    })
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

--- Starts a review of `notes` against `base`, or against another when that is
--- gone.
---@param root     string
---@param base     agent.review.WorkingTree | agent.review.Branch | agent.review.Commit
---@param notes    agent.review.Notes
---@param on_begun fun(review: agent.review.Active)
local function open_review(root, base, notes, on_begun)
  local rev, why = wait(git.resolve, root, base)
  if rev then
    on_begun(begin(root, rev, {
      base = base,
      reviewed = notes.reviewed,
      comments = notes.comments,
      message = notes.message
    }))
    return
  end
  notify.warn(("can't compare with %s any more, pick something else. %d comment(s) are kept.\n%s"):format(git.label(base), #notes.comments, why))
  pick_base(root, function (other) open_review(root, other, notes, on_begun) end)
end

---@param root string
local function start_fresh(root)
  pick_base(root, function (base)
    open_review(root, base, { reviewed = {}, comments = {} }, function (review)
      notify.info(("reviewing vs %s (%s)"):format(git.label(review.base), short_rev(review)))
    end)
  end)
end

---@param root  string
---@param saved agent.review.Saved
local function resume(root, saved)
  open_review(root, saved.base, saved, function (review)
    notify.info(("resumed review (%d comment(s))"):format(#review.comments))
  end)
end

---@param review agent.review.Active
---@return string? what is in it to send, nil when there is nothing
local function contents(review)
  local parts = {}
  if #review.comments > 0 then parts[1] = ("%d pending comment(s)"):format(#review.comments) end
  if review.message then parts[#parts + 1] = "the message" end
  if #parts > 0 then return table.concat(parts, " and ") end
end

function M.start()
  local review = active
  if review then
    if not editable(review) then return end
    local unsent = contents(review)
    if unsent then
      ui_utils.confirm(("Exit review? %s will be discarded."):format((unsent:gsub("^%l", string.upper))), function (choice)
        if choice == "Ok" and is_current(review) then finish(review) end
      end)
    else
      finish(review)
    end
    return
  end

  local root = agent_session.repo_root(vim.api.nvim_buf_get_name(0))
  if not root then
    notify.warn("not in a git repo")
    return
  end

  local found = store.read(root)
  if found.kind == "saved" then
    local saved = found.saved
    vim.ui.select(
      { "resume", "start fresh" },
      {
        prompt = ("Resume review? %d comment(s), %d file(s) marked"):format(#saved.comments, #saved.reviewed)
      },
      function (choice)
        if choice == "resume" then
          resume(root, saved)
        elseif choice == "start fresh" then
          start_fresh(root)
        end
      end
    )
    return
  end

  if found.kind == "unreadable" then
    notify.warn(("the saved review can't be read: %s. A new one moves it to a directory beside it called kept:\n%s"):format(found.why, found.path))
  end
  start_fresh(root)
end

---@param review agent.review.Active
---@param files  (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]
---@return agent.review.FileItem[]
local function unreviewed_first(review, files)
  local todo, done = {}, {}
  for _, file in ipairs(files) do
    table.insert(review.reviewed[file.path] and done or todo, {
      text = vim.fn.strtrans(file.path),
      file = review.root .. "/" .. file.path,
      changed = file
    })
  end
  return vim.list_extend(todo, done)
end

---@param review agent.review.Active
---@param files  (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]
---@return string
local function changed_title(review, files)
  local adds, dels = 0, 0
  for _, file in ipairs(files) do
    if file.counts then adds, dels = adds + file.counts.add, dels + file.counts.del end
  end
  return ("changed vs %s   +%d -%d"):format(short_rev(review), adds, dels)
end

---@param review agent.review.Active
---@param path   string
---@return boolean reviewed whether it is now
local function toggle(review, path)
  local now = not review.reviewed[path]
  review.reviewed[path] = now or nil
  save(review)
  return now
end

---@param review agent.review.Active
---@param files  (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]
---@return snacks.Picker
local function pick_changed(review, files)
  return Snacks.picker.pick({
    source = "agent_review_files",
    title = changed_title(review, files),
    finder = function () return unreviewed_first(review, review.changed or files) end,
    format = function (item)
      local segs = review.reviewed[item.changed.path] and { { "✓ ", "DiagnosticOk" }, { item.text, "Comment" } }
        or { { "  " }, { item.text, "SnacksPickerFile" } }
      local counts = item.changed.counts
      if counts then
        segs[#segs + 1] = { "  +" .. counts.add, "Added" }
        segs[#segs + 1] = { " -" .. counts.del, "Removed" }
      end
      return segs
    end,
    preview = function (ctx)
      Snacks.picker.preview.cmd(git.diff_cmd(review.root, review.rev, ctx.item.changed), ctx, { ft = "diff" })
    end,
    confirm = function (picker, item)
      ---@cast item agent.review.FileItem?
      picker:close()
      if item then vim.schedule(function() open_in_diff(review, item.file) end) end
    end,
    actions = {
      agent_toggle_reviewed = function (picker, item)
        if not (item and is_current(review)) then return end
        local now = toggle(review, item.changed.path)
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
  local function no_changes() notify.info("no changes vs " .. short_rev(review)) end

  local cached = review.changed
  local picker = cached and #cached > 0 and pick_changed(review, cached) or nil
  if cached and not picker then no_changes() end
  review.refresh:close()
  review.refresh = refresh(review.root, review.base, function (rev, files)
    update(review, rev, files)
    if picker then
      if not picker.closed then
        picker.title = changed_title(review, files)
        picker:update_titles()
        picker:refresh()
      end
    elseif #files > 0 then
      pick_changed(review, files)
    elseif not cached then
      no_changes()
    end
  end)
end

function M.toggle_reviewed()
  local review = require_review()
  if not review then return end
  local file = buf_utils.file_path(vim.api.nvim_get_current_buf())
  if not file then
    notify.warn("not a reviewable file")
    return
  end
  local path = vim.fs.relpath(review.root, file)
  if not path then
    notify.warn("file is outside the reviewed repo")
    return
  end
  local now = toggle(review, path)
  notify.info(("%s %s (%s reviewed)"):format(now and "✓ marked" or "○ unmarked", path, progress(review)))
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
  local file = buf_utils.file_path(buf)
  if not file then
    notify.warn("can only comment on file buffers")
    return
  end
  local path = vim.fs.relpath(review.root, file)
  if not path then
    notify.warn("file is outside the reviewed repo")
    return
  end

  ---@type agent.review.WholeFile | agent.review.Lines
  local anchor = { kind = "file" }
  if opts.file_level ~= true then
    local s, e
    if opts.range then
      s, e = math.min(opts.range[1], opts.range[2]), math.max(opts.range[1], opts.range[2])
    else
      s, e = target_range()
    end
    if vim.bo[buf].modified then vim.cmd("silent! update") end
    e = math.min(e, vim.api.nvim_buf_line_count(buf))
    s = math.min(s, e)
    anchor = { kind = "lines", lnum = s, code = vim.api.nvim_buf_get_lines(buf, s - 1, e, false) }
    highlight_range(buf, s, e)
  end

  ---@type agent.review.Comment
  local comment = { path = path, ft = vim.bo[buf].filetype, text = "", anchor = anchor }
  ui.new_prompt(function (text)
    comment.text = vim.trim(text)
    if is.empty(comment.text) or not (is_current(review) and editable(review)) then return end
    local c = placed(comment)
    c.bufnr = buf
    review.comments[#review.comments + 1] = c
    render(c)
    save(review)
    notify.info(("comment added (%d pending)"):format(#review.comments))
  end,
    {
      title = (" review: %s   (<C-s> submit, q cancel) "):format(format.location(comment)),
      split = true,
      on_close = function () clear_highlight(buf) end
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
    review.message = store.message(text)
    save(review)
    notify.info(review.message and "review message set" or "review message cleared")
  end,
    {
      title = " review message   (<C-s> save, q cancel) ",
      initial = review.message or "",
      allow_empty = true,
      split = true
    })
end

---@param review agent.review.Active
---@return agent.review.Placed? comment, integer? index
local function comment_at_cursor(review)
  local buf = vim.api.nvim_get_current_buf()
  local line = vim.fn.line(".")
  for i, c in ipairs(review.comments) do
    if c.bufnr == buf then
      local first, last = lines_of(c)
      if line >= first and line <= last then return c, i end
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
  save(review)
  notify.info(("comment removed (%d pending)"):format(#review.comments))
end

function M.edit_comment()
  local review = editable(require_review())
  if not review then return end
  local c = comment_at_cursor(review)
  if not c then return end
  local buf = vim.api.nvim_get_current_buf()
  highlight_range(buf, lines_of(c))
  ui.new_prompt(function (text)
    text = vim.trim(text)
    if is.empty(text) or not (is_current(review) and editable(review)) then return end
    c.saved.text = text
    render(c)
    save(review)
    notify.info("comment updated")
  end,
    {
      title = (" edit comment: %s   (<C-s> save, q cancel) "):format(c.saved.path),
      initial = c.saved.text,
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

  ---@type agent.review.CommentItem[]
  local items = {}
  for _, c in ipairs(comments) do
    local first = vim.split(c.saved.text, "\n", { plain = true })[1]
    items[#items + 1] = {
      text = vim.fn.strtrans(format.location(current(c))) .. "  " .. first,
      file = review.root .. "/" .. c.saved.path,
      pos = { (lines_of(c)), 0 },
      comment = c
    }
  end

  Snacks.picker.pick({
    source = "agent_review_comments",
    title = ("review comments (%d)"):format(#comments),
    items = items,
    format = function (item) return { { item.text } } end,
    preview = function (ctx)
      local comment = current(ctx.item.comment)
      local text = ("# %s\n\n%s"):format(format.location(comment), format.body(comment))
      ctx.preview:set_lines(vim.split(text, "\n", { plain = true }))
      ctx.preview:set_title(vim.fn.strtrans(comment.path))
    end,
    confirm = function (picker, item)
      ---@cast item agent.review.CommentItem?
      picker:close()
      if item then
        vim.schedule(function () open_in_diff(review, item.file, item.pos) end)
      end
    end
  })
end

---@param review agent.review.Active
---@param text   string
---@param to     string
local function deliver(review, text, to)
  local sent = ("sent %d comment(s) to %s"):format(#review.comments, to)
  local task = vim.async.run(delivery.hand_over, review.root, text, to)
  review.sending = task
  task:on_complete(function (err, outcome)
    review.sending = nil
    if err ~= nil then error(task:traceback(err), 0) end
    if outcome ~= "sent" then return end
    notify.info(sent)
    if is_current(review) then finish(review) end
  end)
end

---@param review agent.review.Active
---@param to     string
local function preview_send(review, to)
  local pages = format.pages(snapshot(review, current))
  local total = #pages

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
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(page, "\n", { plain = true }))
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
    if not (is_current(review) and editable(review)) then return end
    if vim.deep_equal(pages, format.pages(snapshot(review, current))) then
      deliver(review, format.join(pages), to)
    else
      notify.warn("the review changed while you looked at it. This is how it is now")
      M.submit()
    end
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
  if not contents(review) then
    notify.warn("nothing to send (no comments or message)")
    return
  end
  recipient.for_review(review.root, function (to)
    if is_current(review) and editable(review) then preview_send(review, to) end
  end)
end

function M.reset()
  local review = editable(require_review())
  if review then finish(review) end
end

return M
