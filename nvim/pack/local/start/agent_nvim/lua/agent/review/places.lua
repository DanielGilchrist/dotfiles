local config = require("agent.config")
local anchors = require("agent.review.anchor")
local format = require("agent.review.format")
local buf_utils = require("utils.buf")
local file_utils = require("utils.file")

--- Keeps the comments of a review on their code, in the files and in the
--- buffers that show them.
---@class AgentReviewPlaces
local M = {}

---@class agent.review.Placed
---@field id    integer Its extmark, wherever it is shown
---@field saved agent.review.Comment With the lines where they are in the file, or were

---@class agent.review.Places
---@field root     string
---@field comments agent.review.Placed[]
---@field texts    table<string, string[]?> The files that have comments, as the saved lines of those are in them
---@field bufs     table<string, integer?> The buffer each file was last shown in

--- A comment that is still being written.
---@class agent.review.Draft
---@field placed agent.review.Placed
---@field place  agent.review.Place Where it is in its buffer
---@field lines  string[]? The file its saved lines are in

local ns = vim.api.nvim_create_namespace("agent_review")
--- Where the code of comments is while its buffer changes, when that is known.
local code_ns = vim.api.nvim_create_namespace("agent_review_code")
local next_comment_id = 1

---@param review agent.review.Places
---@param path   string
---@return integer? buf the one showing the file, when it is loaded
local function shown_in(review, path)
  local buf = review.bufs[path]
  if buf and vim.api.nvim_buf_is_loaded(buf) then return buf end
end

---@param review    agent.review.Places
---@param path      string
---@param encoding? string
---@return agent.review.Text text without lines when the file is gone
local function text_in(review, path, encoding)
  local bytes = file_utils.read(review.root .. "/" .. path)
  return anchors.text(bytes and file_utils.lines(bytes, encoding) or {})
end

---@param buf integer
---@return agent.review.Text
local function text_of(buf)
  return anchors.text(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
end

---@type agent.review.Place
local WHOLE_FILE = { kind = "file", lnum = 1, last = 1 }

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

--- Takes the marks of a comment out of the buffer it is in.
---@param review agent.review.Places
---@param c      agent.review.Placed
local function forget(review, c)
  local buf = review.bufs[c.saved.path]
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_del_extmark(buf, ns, c.id)
    vim.api.nvim_buf_del_extmark(buf, code_ns, c.id)
  end
end

---@param saved agent.review.Comment
---@return agent.review.Placed
local function placed(saved)
  local id = next_comment_id
  next_comment_id = id + 1
  return { id = id, saved = saved }
end

---@param root  string
---@param saved agent.review.Comment[]
---@return agent.review.Places
function M.new(root, saved)
  return { root = root, comments = vim.tbl_map(placed, saved), texts = {}, bufs = {} }
end

--- Takes the marks of all comments out of the buffers they are in.
---@param review agent.review.Places
function M.hide(review)
  for _, c in ipairs(review.comments) do forget(review, c) end
end

---@param review agent.review.Places
---@param c      agent.review.Placed
function M.remove(review, c)
  forget(review, c)
  review.comments = vim.tbl_filter(function (other) return other ~= c end, review.comments)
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

---@param review agent.review.Places
---@param path   string
---@return agent.review.Placed[]
local function comments_on(review, path)
  return vim.tbl_filter(function (c) return c.saved.path == path end, review.comments)
end

--- Finds the comments on a file in `text`, which is what is in the file, or in
--- a buffer with unsaved changes to it. Only where they are in the file is saved.
---@param review agent.review.Places
---@param path   string
---@param text   agent.review.Text
---@param buf?   integer The one `text` is in
---@return table<integer, agent.review.Place> places by the id of the comment
local function find(review, path, text, buf)
  local unsaved = buf ~= nil and vim.bo[buf].modified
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
---@param review agent.review.Places
---@param path   string
---@param buf    integer
---@return table<integer, agent.review.Place> places by the id of the comment
local function show(review, path, buf)
  local places = find(review, path, text_of(buf), buf)
  local saved = not vim.bo[buf].modified
  for _, c in ipairs(comments_on(review, path)) do
    if saved then c.saved.encoding = vim.bo[buf].fileencoding end
    local place = places[c.id]
    if place.kind == "found" then follow_in(c, buf, place) end
    render(buf, c, place)
  end
  return places
end

--- Finds the comments on a file in the file, whatever its buffer has.
---@param review agent.review.Places
---@param path   string
---@return table<integer, agent.review.Place> places by the id of the comment
local function find_in_file(review, path)
  local c = comments_on(review, path)[1]
  return find(review, path, text_in(review, path, c and c.saved.encoding))
end

---@generic P: agent.review.Place | agent.review.FilePlace
---@param review agent.review.Places
---@param look   fun(path: string, buf: integer?): table<integer, P> The places by the id of the comment
---@return { comment: agent.review.Comment, place: P }[]
local function locate(review, look)
  ---@type table<string, table<integer, P>?>
  local by_path = {}
  ---@type { comment: agent.review.Comment, place: P }[]
  local out = {}
  for i, c in ipairs(review.comments) do
    local path = c.saved.path
    local places = by_path[path] or look(path, shown_in(review, path))
    by_path[path] = places
    out[i] = { comment = c.saved, place = places[c.id] }
  end
  return out
end

--- Where the user finds the comments: in the buffer of a file that is open, else
--- in the file.
---@param review agent.review.Places
---@return agent.review.Located[]
function M.listed(review)
  return locate(review, function (path, buf)
    if buf then return show(review, path, buf) end
    return find_in_file(review, path)
  end)
end

--- Where an agent finds the comments, which reads the files and not the buffers.
---@param review agent.review.Places
---@return agent.review.Sent[]
function M.to_send(review)
  return locate(review, function (path, buf)
    local shown = buf and vim.bo[buf].modified and show(review, path, buf) or {}
    ---@type table<integer, agent.review.FilePlace>
    local places = {}
    for id, place in pairs(find_in_file(review, path)) do
      local here = shown[id]
      local unsaved = place.kind == "outdated" and here ~= nil and here.kind == "found"
      places[id] = { kind = unsaved and "unsaved" or place.kind, lnum = place.lnum, last = place.last }
    end
    return places
  end)
end

--- Shows the comments on the file in `buf`.
---@param review agent.review.Places
---@param buf    integer
---@return table<integer, agent.review.Place>? places by the id of the comment, nil when it has none or isn't loaded
function M.show_comments(review, buf)
  if not vim.api.nvim_buf_is_loaded(buf) then return end
  local file = buf_utils.file_path(buf)
  for _, c in ipairs(review.comments) do
    local path = c.saved.path
    if review.root .. "/" .. path == file then
      review.bufs[path] = buf
      return show(review, path, buf)
    end
  end
end

--- Shows the comments anew in a buffer that has other lines or another name.
---@param review agent.review.Places
---@param buf    integer
---@return table<integer, agent.review.Place>? places by the id of the comment, nil when it has none or isn't loaded
function M.replace_comments(review, buf)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, code_ns, 0, -1)
  local file = buf_utils.file_path(buf)
  for path, shown in pairs(review.bufs) do
    if shown == buf and review.root .. "/" .. path ~= file then review.bufs[path] = nil end
  end
  return M.show_comments(review, buf)
end

--- The line of the file that a line of its buffer is, or was before the unsaved
--- changes. All comments on the file have theirs in it from then on.
---@param review agent.review.Places
---@param path   string
---@param buf    integer
---@param shown  agent.review.Text What is in the buffer
---@param lnum   integer
---@return integer
local function lnum_in_file(review, path, buf, shown, lnum)
  local unsaved = vim.bo[buf].modified
  local now = unsaved and text_in(review, path, vim.bo[buf].fileencoding).lines or shown.lines
  local before = review.texts[path]
  if before then
    local follow = anchors.follow(before, now)
    for _, c in ipairs(comments_on(review, path)) do
      local anchor = c.saved.anchor
      if anchor.kind == "lines" then anchor.lnum = follow(anchor.lnum) end
    end
  end
  review.texts[path] = now
  return unsaved and anchors.follow(shown.lines, now)(lnum) or lnum
end

--- Starts a comment on a file in `buf`, which follows its lines from then on.
--- It is to be added or discarded.
---@param review agent.review.Places
---@param path   string
---@param buf    integer
---@param range? [integer, integer] Its lines, nil for the whole file
---@return agent.review.Draft
function M.draft(review, path, buf, range)
  review.bufs[path] = buf
  ---@type agent.review.Comment
  local saved = { path = path, ft = vim.bo[buf].filetype, text = "", encoding = vim.bo[buf].fileencoding, anchor = { kind = "file" } }
  if not range then return { placed = placed(saved), place = WHOLE_FILE } end

  local first, last = range[1], range[2]
  local text = text_of(buf)
  local code = vim.list_slice(text.lines, first, last)
  saved.anchor = {
    kind = "lines",
    lnum = lnum_in_file(review, path, buf, text, first),
    code = code,
    around = anchors.around(text, first, #code)
  }
  local c = placed(saved)
  ---@type agent.review.Place
  local place = { kind = "found", lnum = first, last = last }
  follow_in(c, buf, place)
  return { placed = c, place = place, lines = review.texts[path] }
end

---@param review agent.review.Places
---@param draft  agent.review.Draft
---@param text   string
function M.add(review, draft, text)
  local c = draft.placed
  local path, anchor = c.saved.path, c.saved.anchor
  c.saved.text = text
  local now = review.texts[path]
  if anchor.kind == "lines" and draft.lines and now then anchor.lnum = anchors.follow(draft.lines, now)(anchor.lnum) end
  review.comments[#review.comments + 1] = c
  local buf = shown_in(review, path)
  if buf then M.show_comments(review, buf) end
end

--- Drops a comment that wasn't added after all, and does nothing to one that was.
---@param review agent.review.Places
---@param draft  agent.review.Draft
function M.discard(review, draft)
  if not vim.list_contains(review.comments, draft.placed) then forget(review, draft.placed) end
end

return M
