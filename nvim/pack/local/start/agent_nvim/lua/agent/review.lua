local config = require("agent.config")
local recipient = require("agent.recipient")
local anchors = require("agent.review.anchor")
local delivery = require("agent.review.delivery")
local diff = require("agent.review.diff")
local format = require("agent.review.format")
local git = require("agent.review.git")
local store = require("agent.review.store")
local ui = require("agent.ui")
local buf_utils = require("utils.buf")
local file_utils = require("utils.file")
local is = require("utils.is")
local ui_utils = require("utils.ui")
local notify = require("utils.notify").with_title("agent review")

---@class agent.review.Placed
---@field id    integer Its extmark, wherever it is shown
---@field bufnr integer?
---@field saved agent.review.Comment With the lines where they are in the file, or were

---@class agent.review.CommentItem: snacks.picker.finder.Item
---@field file    string
---@field located agent.review.Located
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
---@field texts    table<string, string[]?> The files that have comments, as the saved lines of those are in them
---@field refresh  vim.async.Task<nil>
---@field sending  vim.async.Task<agent.Outcome? ...>?

---@class AgentReview
local M = {}

---@type agent.review.Active?
local active

--- The questions before a review starts, since git and the user take a while.
---@type vim.async.Task<nil>?
local starting

local ns = vim.api.nvim_create_namespace("agent_review")
--- Where the code of comments is while its buffer changes, when that is known.
local code_ns = vim.api.nvim_create_namespace("agent_review_code")
local edit_ns = vim.api.nvim_create_namespace("agent_review_editing")
local active_group = vim.api.nvim_create_augroup("agent_review_active", { clear = true })

local next_comment_id = 1

--- Raises what goes wrong in `task`, unless it was closed because nobody
--- wants its answer any more.
---@param task vim.async.Task<nil>
local function raise_unless_closed(task)
  task:on_complete(function (err)
    if err ~= nil and err ~= "closed" then error(task:traceback(err), 0) end
  end)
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
---@return integer? buf the one showing its file, when it is loaded
local function shown_in(c)
  local buf = c.bufnr
  if buf and vim.api.nvim_buf_is_loaded(buf) then return buf end
end

---@param file string
---@param buf? integer The one it is loaded in, which knows its encoding
---@return agent.review.Text text without lines when the file is gone
local function text_in(file, buf)
  local text = file_utils.read(file)
  if not text then return anchors.text({}) end
  local encoding = buf and vim.bo[buf].fileencoding or ""
  if encoding ~= "" and encoding ~= "utf-8" then text = vim.iconv(text, encoding, "utf-8") or text end
  text = text:gsub("^\239\187\191", ""):gsub("\n$", "")
  return anchors.text(vim.split(text, "\n", { plain = true }))
end

---@param buf integer
---@return agent.review.Text
local function text_of(buf)
  return anchors.text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
end

---@type agent.review.Place
local WHOLE_FILE = { kind = "file", lnum = 1, last = 1 }

---@param review agent.review.Active
---@return agent.review.Saved
local function snapshot(review)
  local reviewed = vim.tbl_keys(review.reviewed)
  table.sort(reviewed)
  return {
    base = review.base,
    reviewed = reviewed,
    comments = vim.tbl_map(function (c) return c.saved end, review.comments),
    message = review.message
  }
end

---@param review agent.review.Active
local function save(review)
  local saved, note = store.write(review.root, snapshot(review))
  if not saved then
    notify.error("couldn't save the review: " .. note)
  elseif note then
    notify.warn("another Neovim reviews this repo too. What it saved is kept in\n" .. note)
  end
end

---@param buf   integer
---@param c     agent.review.Placed
---@param place agent.review.Place
local function render(buf, c, place)
  local cfg = config.review
  local prefix = "  " .. cfg.icon .. " "
  local indent = "    "

  local win = vim.fn.bufwinid(buf)
  local width = vim.o.columns
  if win ~= -1 then
    local info = vim.fn.getwininfo(win)[1]
    if info then width = info.width - (info.textoff or 0) end
  end

  local whole_file = place.kind == "file"
  local label = whole_file and "(file) " or place.kind == "outdated" and "(outdated) " or ""
  ---@type [string, string][][]
  local virt = {}
  for i, line in ipairs(format.wrap(label .. c.saved.text, width - #indent - 2)) do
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
    row = place.lnum - 1
    mark.end_row = place.last - 1
    mark.hl_group = cfg.range_hl
  end
  vim.api.nvim_buf_set_extmark(buf, ns, row, 0, mark)
end

---@param c agent.review.Placed
local function forget(c)
  if c.bufnr and vim.api.nvim_buf_is_valid(c.bufnr) then
    vim.api.nvim_buf_del_extmark(c.bufnr, ns, c.id)
    vim.api.nvim_buf_del_extmark(c.bufnr, code_ns, c.id)
  end
end

---@param saved agent.review.Comment
---@return agent.review.Placed
local function placed(saved)
  local id = next_comment_id
  next_comment_id = id + 1
  return { id = id, saved = saved }
end

---@param c     agent.review.Placed
---@param buf   integer
---@return integer? lnum nil when its lines were deleted there, or never found
local function followed(c, buf)
  local mark = vim.api.nvim_buf_get_extmark_by_id(buf, code_ns, c.id, { details = true })
  if mark[1] and not (mark[3] and mark[3].invalid) then return mark[1] + 1 end
end

---@param c     agent.review.Placed
---@param buf   integer
---@param place agent.review.Place
local function follow_in(c, buf, place)
  vim.api.nvim_buf_set_extmark(buf, code_ns, place.lnum - 1, 0, {
    id = c.id,
    end_row = place.last,
    end_col = 0,
    strict = false,
    invalidate = true
  })
end

---@param review agent.review.Active
---@param path   string
---@return agent.review.Placed[]
local function comments_on(review, path)
  return vim.tbl_filter(function (c) return c.saved.path == path end, review.comments)
end

--- Finds the comments on a file in `text`, which is what is in the file, or in
--- a buffer with unsaved changes to it. Only where they are in the file is saved.
---@param review  agent.review.Active
---@param path    string
---@param text    agent.review.Text
---@param unsaved boolean
---@param buf?    integer The one `text` is in
---@return table<integer, agent.review.Place> places by the id of the comment
local function find(review, path, text, unsaved, buf)
  local before = review.texts[path]
  local same = before ~= nil and vim.deep_equal(before, text.lines)
  ---@type (fun(lnum: integer): integer)?
  local follow
  ---@param lnum integer
  ---@return integer
  local function now(lnum)
    if not before or same then return lnum end
    follow = follow or anchors.follow(before, text.lines)
    return follow(lnum)
  end

  ---@type table<integer, agent.review.Place>
  local places = {}
  ---@type agent.review.Lines[]
  local lost = {}
  local found = false
  for _, c in ipairs(comments_on(review, path)) do
    local anchor = c.saved.anchor
    places[c.id] = WHOLE_FILE
    if anchor.kind == "lines" then
      local place, certain = anchors.locate(anchor, text, buf and followed(c, buf) or now(anchor.lnum))
      if not certain then anchors.note_copies(anchor, text) end
      places[c.id] = place
      if place.kind == "outdated" then
        lost[#lost + 1] = anchor
      elseif not unsaved then
        found = true
        anchor.lnum = place.lnum
        if certain and not same then anchor.around = anchors.around(text, place.lnum, #anchor.code) end
      end
    end
  end
  if not found then return places end
  for _, anchor in ipairs(lost) do anchor.lnum = now(anchor.lnum) end
  review.texts[path] = text.lines
  return places
end

--- Shows the comments on a file where they are in its buffer.
---@param review agent.review.Active
---@param path   string
---@param buf    integer
---@return table<integer, agent.review.Place> places by the id of the comment
local function show(review, path, buf)
  local places = find(review, path, text_of(buf), vim.bo[buf].modified, buf)
  for _, c in ipairs(comments_on(review, path)) do
    local place = places[c.id]
    if place.kind == "found" then follow_in(c, buf, place) end
    render(buf, c, place)
  end
  return places
end

--- Finds the comments on a file in the file, whatever its buffer has.
---@param review agent.review.Active
---@param path   string
---@param buf?   integer
---@return table<integer, agent.review.Place> places by the id of the comment
local function find_in_file(review, path, buf)
  return find(review, path, text_in(review.root .. "/" .. path, buf), false)
end

---@generic P: agent.review.Place | agent.review.FilePlace
---@param review agent.review.Active
---@param look   fun(path: string, buf: integer?): table<integer, P> The places by the id of the comment
---@return { comment: agent.review.Comment, place: P }[]
local function locate(review, look)
  ---@type table<string, table<integer, P>?>
  local by_path = {}
  ---@type { comment: agent.review.Comment, place: P }[]
  local out = {}
  for i, c in ipairs(review.comments) do
    local path = c.saved.path
    local places = by_path[path] or look(path, shown_in(c))
    by_path[path] = places
    out[i] = { comment = c.saved, place = places[c.id] }
  end
  return out
end

--- Where the user finds the comments: in the buffer of a file that is open, else
--- in the file.
---@param review agent.review.Active
---@return agent.review.Located[]
local function listed(review)
  return locate(review, function (path, buf)
    if buf then return show(review, path, buf) end
    return find_in_file(review, path)
  end)
end

--- Where an agent finds the comments, which reads the files and not the buffers.
---@param review agent.review.Active
---@return agent.review.Sent[]
local function to_send(review)
  return locate(review, function (path, buf)
    local shown = buf and vim.bo[buf].modified and show(review, path, buf) or {}
    ---@type table<integer, agent.review.FilePlace>
    local places = {}
    for id, place in pairs(find_in_file(review, path, buf)) do
      local here = shown[id]
      local unsaved = place.kind == "outdated" and here ~= nil and here.kind == "found"
      places[id] = { kind = unsaved and "unsaved" or place.kind, lnum = place.lnum, last = place.last }
    end
    return places
  end)
end

---@param review agent.review.Active
---@return string[]
local function pages_of(review)
  return format.pages(to_send(review), review.message)
end

--- Shows the comments on the file in `buf`.
---@param review agent.review.Active
---@param buf    integer
---@return table<integer, agent.review.Place>? places by the id of the comment, nil when it has none
local function show_comments(review, buf)
  local file = buf_utils.file_path(buf)
  ---@type string?
  local path
  for _, c in ipairs(review.comments) do
    if review.root .. "/" .. c.saved.path == file then
      c.bufnr = buf
      path = c.saved.path
    end
  end
  if path then return show(review, path, buf) end
end

--- The line of the file that a line of its buffer is, or was before the unsaved
--- changes. All comments on the file have theirs in it from then on.
---@param review agent.review.Active
---@param path   string
---@param buf    integer
---@param shown  agent.review.Text What is in the buffer
---@param lnum   integer
---@return integer
local function lnum_in_file(review, path, buf, shown, lnum)
  local now = text_in(review.root .. "/" .. path, buf).lines
  local before = review.texts[path]
  if before then
    local follow = anchors.follow(before, now)
    for _, c in ipairs(comments_on(review, path)) do
      local anchor = c.saved.anchor
      if anchor.kind == "lines" then anchor.lnum = follow(anchor.lnum) end
    end
  end
  review.texts[path] = now
  return anchors.follow(shown.lines, now)(lnum)
end

--- Shows the comments anew in a buffer that has other lines or another name.
---@param review agent.review.Active
---@param buf    integer
local function replace_comments(review, buf)
  for _, c in ipairs(review.comments) do
    if c.bufnr == buf then
      forget(c)
      c.bufnr = nil
    end
  end
  if show_comments(review, buf) then save(review) end
end

---@param review agent.review.Active
---@param file   string
---@param pos?   snacks.picker.Pos
local function open_in_diff(review, file, pos)
  if not is_current(review) then return end
  vim.cmd.edit({ args = { file }, magic = { file = false, bar = false } })
  diff.attach(vim.api.nvim_get_current_buf())
  if pos then pcall(vim.api.nvim_win_set_cursor, 0, pos) end
end

---@param review agent.review.Active
local function start_tracking(review)
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = active_group,
    callback = function (args)
      diff.attach(args.buf)
      show_comments(review, args.buf)
    end
  })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufFilePost" }, {
    group = active_group,
    callback = function (args) replace_comments(review, args.buf) end
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave" }, {
    group = active_group,
    callback = function (args) show_comments(review, args.buf) end
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = active_group,
    callback = function (args)
      if show_comments(review, args.buf) then save(review) end
    end
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = active_group,
    callback = function () save(review) end
  })
end

---@param review agent.review.Active
---@param rev    string
---@param files  (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]
local function update(review, rev, files)
  review.changed = files
  if rev == review.rev then return end
  review.rev = rev
  diff.compare_with(rev)
end

---@param root     string
---@param base     agent.review.WorkingTree | agent.review.Branch | agent.review.Commit
---@param known    string? What `base` is, when git just said so
---@param on_files fun(rev: string, files: (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[])
---@return vim.async.Task<nil>
local function refresh(root, base, known, on_files)
  local task = vim.async.run(function ()
    local rev, unresolved = known, nil
    if not rev then rev, unresolved = git.resolve(root, base) end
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
  end):detach()
  raise_unless_closed(task)
  return task
end

---@param review agent.review.Active
local function finish(review)
  review.refresh:close()
  vim.api.nvim_clear_autocmds({ group = active_group })
  diff.close()
  for _, c in ipairs(review.comments) do
    forget(c)
  end
  active = nil
  local left, why = store.clear(review.root)
  if not left then
    notify.error("couldn't delete the saved review: " .. why)
  else
    if left.others then notify.warn("another Neovim saved its own review of this repo, that one is still there") end
    if left.older then
      notify.warn("a review of this repo saved by an older version is kept in\n" .. left.older)
    end
  end
  notify.info("review ended")
end

---@param root  string
---@param rev   string
---@param saved agent.review.Saved
---@return agent.review.Active
local function begin(root, rev, saved)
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
    texts = {},
    refresh = refresh(root, saved.base, rev, function (now, files) update(review, now, files) end)
  }
  active = review
  start_tracking(review)
  diff.open(root, rev)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and show_comments(review, buf) then diff.attach(buf) end
  end
  save(review)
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
  if active then diff.next_hunk() end
end

function M.prev_hunk()
  if active then diff.prev_hunk() end
end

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

--- Whether the user went elsewhere while git answered.
---@param origin agent.Origin
---@return boolean
local function left(origin)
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
  if left(origin) then return end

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
local function pick_base(root, origin)
  local branch = git.branch(root)
  if left(origin) then return end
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

--- Starts a review of `notes` against `base`, or against another when there is
--- none or it is gone.
---@async
---@param root   string
---@param base   (agent.review.WorkingTree | agent.review.Branch | agent.review.Commit)?
---@param notes  agent.review.Notes
---@param origin agent.Origin
---@return agent.review.Active? review nil when the user picked nothing or went elsewhere
local function open_review(root, base, notes, origin)
  base = base or pick_base(root, origin)
  if not base then return end
  local rev, why = git.resolve(root, base)
  if left(origin) then return end
  if rev then
    return begin(root, rev, {
      base = base,
      reviewed = notes.reviewed,
      comments = notes.comments,
      message = notes.message
    })
  end
  notify.warn(("can't compare with %s any more, pick something else. %d comment(s) are kept.\n%s"):format(git.label(base), #notes.comments, why))
  return open_review(root, nil, notes, origin)
end

---@async
---@param root   string
---@param origin agent.Origin
local function start_fresh(root, origin)
  local review = open_review(root, nil, { reviewed = {}, comments = {} }, origin)
  if review then notify.info(("reviewing vs %s (%s)"):format(git.label(review.base), short_rev(review))) end
end

---@async
---@param dir    string
---@param origin agent.Origin
local function start_in(dir, origin)
  local root = git.root(dir)
  if not root then
    notify.warn("not in a git repo")
    return
  end
  if left(origin) then return end

  local found = store.read(root)
  if found.kind == "saved" then
    local saved = found.saved
    local choice = select({ "resume", "start fresh" }, {
      prompt = ("Resume review? %d comment(s), %d file(s) marked"):format(#saved.comments, #saved.reviewed)
    })
    if choice == "start fresh" then
      start_fresh(root, origin)
    elseif choice == "resume" then
      local review = open_review(root, saved.base, saved, origin)
      if review then notify.info(("resumed review (%d comment(s))"):format(#review.comments)) end
    end
    return
  end

  if found.kind == "unreadable" then
    notify.warn(("the saved review can't be read: %s. A new one moves it to a directory beside it called kept:\n%s"):format(found.why, found.path))
  end
  start_fresh(root, origin)
end

---@param review agent.review.Active
---@return string? what is in it to send, nil when there is nothing
local function contents(review)
  local parts = {}
  if #review.comments > 0 then parts[1] = ("%d pending comment(s)"):format(#review.comments) end
  if review.message then parts[#parts + 1] = "the message" end
  if #parts > 0 then return table.concat(parts, " and ") end
end

---@return string? path of the directory the current buffer is or is in
local function open_directory()
  local path = buf_utils.file_path(0)
  if not path or is.directory(path) then return path end
  local parent = vim.fs.dirname(path)
  if is.directory(parent) then return parent end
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

  if starting then starting:close() end
  local origin = ui.here()
  starting = vim.async.run(start_in, open_directory() or origin.cwd, origin)
  raise_unless_closed(starting)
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
  review.refresh = refresh(review.root, review.base, nil, function (rev, files)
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

  ---@type agent.review.WholeFile | agent.review.Lines, agent.review.Place
  local anchor, place = { kind = "file" }, WHOLE_FILE
  if opts.file_level ~= true then
    local s, e
    if opts.range then
      s, e = math.min(opts.range[1], opts.range[2]), math.max(opts.range[1], opts.range[2])
    else
      s, e = target_range()
    end
    if vim.bo[buf].modified and not require("agent.generate.hunks").is_writing(buf) then vim.cmd("silent! update") end
    e = math.min(e, vim.api.nvim_buf_line_count(buf))
    s = math.min(s, e)
    local text = text_of(buf)
    local code = vim.list_slice(text.lines, s, e)
    anchor = { kind = "lines", lnum = lnum_in_file(review, path, buf, text, s), code = code, around = anchors.around(text, s, #code) }
    place = { kind = "found", lnum = s, last = e }
    highlight_range(buf, s, e)
  end

  ---@type agent.review.Comment
  local comment = { path = path, ft = vim.bo[buf].filetype, text = "", anchor = anchor }
  ui.new_prompt(function (text)
    comment.text = vim.trim(text)
    if is.empty(comment.text) or not (is_current(review) and editable(review)) then return end
    local c = placed(comment)
    review.comments[#review.comments + 1] = c
    if vim.api.nvim_buf_is_loaded(buf) then
      if anchor.kind == "lines" then follow_in(c, buf, place) end
      show_comments(review, buf)
    end
    save(review)
    notify.info(("comment added (%d pending)"):format(#review.comments))
  end,
    {
      title = (" review: %s   (<C-s> submit, q cancel) "):format(format.location(path, place)),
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
---@return agent.review.Placed? comment
---@return agent.review.Place? place
---@return integer? index
local function comment_at_cursor(review)
  local buf = vim.api.nvim_get_current_buf()
  local line = vim.fn.line(".")
  local places = show_comments(review, buf) or {}
  for i, c in ipairs(review.comments) do
    local place = places[c.id]
    if place and line >= place.lnum and line <= place.last then return c, place, i end
  end
  notify.info("no comment under cursor")
  return nil
end

function M.remove_at_cursor()
  local review = editable(require_review())
  if not review then return end
  local c, _, i = comment_at_cursor(review)
  if not (c and i) then return end
  forget(c)
  table.remove(review.comments, i)
  save(review)
  notify.info(("comment removed (%d pending)"):format(#review.comments))
end

function M.edit_comment()
  local review = editable(require_review())
  if not review then return end
  local c, place = comment_at_cursor(review)
  if not (c and place) then return end
  local buf = vim.api.nvim_get_current_buf()
  highlight_range(buf, place.lnum, place.last)
  ui.new_prompt(function (text)
    text = vim.trim(text)
    if is.empty(text) or not (is_current(review) and editable(review)) then return end
    c.saved.text = text
    if shown_in(c) == buf then show_comments(review, buf) end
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
  if #review.comments == 0 then
    notify.info("no pending comments")
    return
  end

  ---@type agent.review.CommentItem[]
  local items = {}
  for _, located in ipairs(listed(review)) do
    local comment, place = located.comment, located.place
    local first = vim.split(comment.text, "\n", { plain = true })[1]
    items[#items + 1] = {
      text = vim.fn.strtrans(format.location(comment.path, place)) .. "  " .. first,
      file = review.root .. "/" .. comment.path,
      pos = { place.lnum, 0 },
      located = located
    }
  end

  Snacks.picker.pick({
    source = "agent_review_comments",
    title = ("review comments (%d)"):format(#items),
    items = items,
    format = function (item) return { { item.text } } end,
    preview = function (ctx)
      local located = ctx.item.located
      local path = located.comment.path
      local text = ("# %s\n\n%s"):format(format.location(path, located.place), format.body(located))
      ctx.preview:set_lines(vim.split(text, "\n", { plain = true }))
      ctx.preview:set_title(vim.fn.strtrans(path))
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
  local pages = pages_of(review)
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
    if vim.deep_equal(pages, pages_of(review)) then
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
  if not active and starting and not starting:completed() then
    starting:close()
    notify.info("review not started")
    return
  end
  local review = editable(require_review())
  if review then finish(review) end
end

return M
