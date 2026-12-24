local config = require("agent.config")
local recipient = require("agent.recipient")
local bases = require("agent.review.base")
local delivery = require("agent.review.delivery")
local diff = require("agent.review.diff")
local format = require("agent.review.format")
local git = require("agent.review.git")
local places = require("agent.review.places")
local preview = require("agent.review.preview")
local store = require("agent.review.store")
local ui = require("agent.ui")
local buf_utils = require("utils.buf")
local is = require("utils.is")
local ui_utils = require("utils.ui")
local notify = require("utils.notify").with_title("agent review")

---@class agent.review.CommentItem: snacks.picker.finder.Item
---@field file    string
---@field located agent.review.Located
---@field pos     snacks.picker.Pos

---@class agent.review.FileItem: snacks.picker.finder.Item
---@field file    string
---@field changed agent.review.Changed | agent.review.Renamed | agent.review.Untracked

---@class agent.review.Active: agent.review.Places
---@field base     agent.review.WorkingTree | agent.review.Branch | agent.review.Commit
---@field rev      string What `base` was when git was last asked
---@field changed  (agent.review.Changed | agent.review.Renamed | agent.review.Untracked)[]?
---@field message  string?
---@field reviewed table<string, true?> By path relative to `root`
---@field refresh  vim.async.Task<nil>
---@field sending  vim.async.Task<agent.Outcome? ...>?

---@class AgentReview
local M = {}

---@type agent.review.Active?
local active

--- The questions before a review starts, since git and the user take a while.
---@type vim.async.Task<nil>?
local starting

local edit_ns = vim.api.nvim_create_namespace("agent_review_editing")
local active_group = vim.api.nvim_create_augroup("agent_review_active", { clear = true })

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

---@param review agent.review.Active
---@return string[]
local function pages_of(review)
  return format.pages(places.to_send(review), review.message)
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
      places.show_comments(review, args.buf)
    end
  })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufFilePost" }, {
    group = active_group,
    callback = function (args)
      if places.replace_comments(review, args.buf) then save(review) end
    end
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave" }, {
    group = active_group,
    callback = function (args) places.show_comments(review, args.buf) end
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = active_group,
    callback = function (args)
      if places.show_comments(review, args.buf) then save(review) end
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
    places.forget(review, c)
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
    comments = vim.tbl_map(places.placed, saved.comments),
    texts = {},
    bufs = {},
    refresh = refresh(root, saved.base, rev, function (now, files) update(review, now, files) end)
  }
  active = review
  start_tracking(review)
  diff.open(root, rev)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and places.show_comments(review, buf) then diff.attach(buf) end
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

--- Starts a review of `notes` against `base`, or against another when there is
--- none or it is gone.
---@async
---@param root   string
---@param base   (agent.review.WorkingTree | agent.review.Branch | agent.review.Commit)?
---@param notes  agent.review.Notes
---@param origin agent.Origin
---@return agent.review.Active? review nil when the user picked nothing or went elsewhere
local function open_review(root, base, notes, origin)
  base = base or bases.pick(root, origin)
  if not base then return end
  local rev, why = git.resolve(root, base)
  if bases.left(origin) then return end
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
  if bases.left(origin) then return end

  local found = store.read(root)
  if found.kind == "saved" then
    local saved = found.saved
    local choice = bases.select({ "resume", "start fresh" }, {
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

  ---@type [integer, integer]?
  local range
  if opts.file_level ~= true then
    ---@type integer, integer
    local s, e
    if opts.range then
      s, e = math.min(opts.range[1], opts.range[2]), math.max(opts.range[1], opts.range[2])
    else
      s, e = target_range()
    end
    if vim.bo[buf].modified and not require("agent.generate.hunks").is_writing(buf) then vim.cmd("silent! update") end
    e = math.min(e, vim.api.nvim_buf_line_count(buf))
    s = math.min(s, e)
    range = { s, e }
    highlight_range(buf, s, e)
  end

  local draft = places.draft(review, path, buf, range)
  ui.new_prompt(function (text)
    if is.empty(text) or not (is_current(review) and editable(review)) then return end
    places.add(review, draft, text)
    save(review)
    notify.info(("comment added (%d pending)"):format(#review.comments))
  end,
    {
      title = (" review: %s   (<C-s> submit, q cancel) "):format(format.location(path, draft.place)),
      split = true,
      on_close = function ()
        clear_highlight(buf)
        vim.schedule(function ()
          if not vim.list_contains(review.comments, draft.placed) then places.forget(review, draft.placed) end
        end)
      end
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
  local shown = places.show_comments(review, buf) or {}
  for i, c in ipairs(review.comments) do
    local place = shown[c.id]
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
  places.forget(review, c)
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
    if vim.api.nvim_buf_is_loaded(buf) then places.show_comments(review, buf) end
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
  for _, located in ipairs(places.listed(review)) do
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
  preview.open(pages, to, function ()
    if not (is_current(review) and editable(review)) then return end
    if vim.deep_equal(pages, pages_of(review)) then
      deliver(review, format.join(pages), to)
    else
      notify.warn("the review changed while you looked at it. This is how it is now")
      M.submit()
    end
  end)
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
