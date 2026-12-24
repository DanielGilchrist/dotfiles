local config = require("agent.config")
local decor = require("agent.generate.decor")
local spans = require("agent.generate.spans")
local timeline = require("agent.generate.timeline")
local util = require("agent.generate.util")
local buf_utils = require("utils.buf")
local notify = require("utils.notify").with_title("agent")

--- Code Claude wrote that the user hasn't accepted or declined yet, per
--- buffer. A hunk outlives the run that wrote it.
---@class AgentGenerateHunks
local M = {}

local NONE_HERE = "no pending hunk under the cursor"
local STILL_WRITING = "claude is still writing this hunk"
local NOTHING_PENDING = "no pending changes"

--- One change of Claude's. Where it is, what it replaced, and whether it is
--- there at all depend on the undo state, so the buffer's timeline has those:
--- undoing a decline, or a run that took it in, brings it back.
---@class agent.gen.Hunk
---@field state   "writing" | "pending" | "accepted"
---@field buf     integer
---@field opened? agent.gen.Opened until its first write

--- The undo state a block was opened at with nothing written yet, which
--- keeps the hunks it had without it.
---@class agent.gen.Opened
---@field state agent.gen.State<agent.gen.Held[]>
---@field spans agent.gen.HunkSpan[]

--- What a buffer held when the run that first touched it began, which
--- decides what resolving its last hunk does with the file. `saved`: the
--- file as on disk. `unsaved`: edits of the user's not yet written, which
--- an automatic write would save behind their back. `created`: a file a
--- `new file` block of the reply made, which never reaches the disk empty.
--- `unwritten`: a buffer the user named for a file that doesn't exist yet.
--- `scratch`: nothing to write to. Once the user writes it, it is `saved`.
---@alias agent.gen.Origin "saved" | "unsaved" | "created" | "unwritten" | "scratch"

--- Whether a reply's `new file` block made the buffer it writes into.
---@alias agent.gen.Provenance "created" | "found"

--- The file on disk as last seen: its modification time and size, or
--- `absent`.
---@alias agent.gen.Stamp string

---@class agent.gen.BufHunks
---@field timeline agent.gen.Timeline<agent.gen.Held[]>
---@field origin   agent.gen.Origin
---@field disk     agent.gen.Stamp when the first hunk came, or the user last wrote it
---@field saved?   table<string, table> the user's own maps on our keys, while ours are there
---@field group    integer
---@field drawn    table<agent.gen.Hunk, agent.gen.Drawn>
---@field touched  table<agent.gen.Hunk, true> | "all" whose marks an edit may have moved off them
---@field hinted?  agent.gen.Hunk the one under the cursor, showing the key hint

---@type table<integer, agent.gen.BufHunks>
local bufs = {}
---@type table<integer, true> buffers whose hint may be out of date, until the next refresh
local dirty = {}
--- What the statuslines last showed, so they are only redrawn when it changes.
local counted = 0

--- A hunk at the current undo state. A pending one with no rows left is a
--- "deletion". `top` to `bottom` are the rows the cursor finds it on.
---@class agent.gen.Placed
---@field hunk     agent.gen.Hunk
---@field kind     "writing" | "lines" | "deletion"
---@field first    integer
---@field stop     integer
---@field original string[] the lines declining it puts back
---@field notes    string[]
---@field top      integer
---@field bottom   integer

--- One the user took all of out again, with nothing to put back, is over.
---@param h      agent.gen.Hunk
---@param before agent.gen.Part[]
---@param rows   integer
---@return boolean
local function is_open(h, before, rows)
  if h.state ~= "pending" then return h.state == "writing" end
  return rows > 0 or #spans.original(before) > 0
end

---@param held agent.gen.Held[]
---@return boolean
local function has_open(held)
  return vim.iter(held):any(function (k) return is_open(k.hunk, k.before, k.rows) end)
end

---@param list agent.gen.HunkSpan[]
---@return agent.gen.HunkSpan[]
local function only_open(list)
  return vim.tbl_filter(function (t) return is_open(t.hunk, t.before, t.stop - t.first) end, list)
end

---@param buf integer
---@return agent.gen.HunkSpan[] of the open hunks, by position
local function open_in(buf)
  local record = bufs[buf]
  return record and only_open(spans.absolute(record.timeline:state().held)) or {}
end

---@param list   agent.gen.HunkSpan[]
---@param state  agent.gen.State<agent.gen.Held[]> the undo state they are at
local function set_spans(list, state)
  state.held = spans.relative(list, state.held)
end

---@param t agent.gen.HunkSpan
---@return agent.gen.Placed
local function as_placed(t)
  local rows, top = t.first < t.stop, math.min(t.first, vim.api.nvim_buf_line_count(t.hunk.buf) - 1)
  return {
    hunk = t.hunk,
    kind = t.hunk.state == "writing" and "writing" or rows and "lines" or "deletion",
    first = t.first,
    stop = t.stop,
    original = spans.original(t.before),
    notes = t.notes,
    top = top,
    bottom = rows and t.stop - 1 or top
  }
end

---@param buf integer
---@return agent.gen.Placed[] by position, a deletion before the rows below it
local function placed_in(buf)
  return vim.tbl_map(as_placed, open_in(buf))
end

---@param h agent.gen.Hunk
---@return agent.gen.Placed? nil when it isn't there at this undo state
local function place_of(h)
  for _, t in ipairs(open_in(h.buf)) do
    if t.hunk == h then return as_placed(t) end
  end
end

---@param t   agent.gen.Placed
---@param row integer 0-based
---@return boolean
local function holds(t, row)
  return t.top <= row and row <= t.bottom
end

---@param buf integer
---@return { kind: "none" } | { kind: "writing" } | { kind: "pending", placed: agent.gen.Placed }
local function pending_at_cursor(buf)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  for _, t in ipairs(open_in(buf)) do
    local near = t.first - 1 <= row and row <= t.stop
    local p = near and as_placed(t)
    if p and holds(p, row) then
      if p.kind == "writing" then return { kind = "writing" } end
      return { kind = "pending", placed = p }
    end
  end
  return { kind = "none" }
end

---@param record agent.gen.BufHunks
---@param t?     agent.gen.Placed
---@param hinted boolean
local function draw_hint(record, t, hinted)
  local drawn = t and record.drawn[t.hunk]
  if t and drawn then decor.hint(t, drawn, hinted) end
end

---@param buf integer
---@param t?  agent.gen.Placed
local function set_hint(buf, t)
  local record = bufs[buf]
  local was = record and record.hinted
  local h = t and t.hunk
  if not record or was == h then return end
  record.hinted = h
  if was then draw_hint(record, place_of(was), false) end
  draw_hint(record, t, true)
end

---@param buf integer
local function refresh_hint(buf)
  if not bufs[buf] then return end
  local here = vim.api.nvim_get_current_buf() == buf and pending_at_cursor(buf) or { kind = "none" }
  set_hint(buf, here.kind == "pending" and here.placed or nil)
end

---@param buf integer
local function hide_hint(buf)
  set_hint(buf, nil)
end

---@param buf integer
---@return agent.gen.HunkSpan[] by position
local function pending_in(buf)
  return vim.tbl_filter(function (t) return t.hunk.state == "pending" end, open_in(buf))
end

---@param buf integer
---@return agent.gen.Placed[] by position
function M.pending(buf)
  return vim.tbl_map(as_placed, pending_in(buf))
end

---@param buf integer
---@return boolean whether it has hunks, pending or being written
function M.any(buf)
  return #open_in(buf) > 0
end

--- Reloads a buffer whose file changed on disk, unless it has hunks, as a
--- reload drops those.
---@param buf integer
function M.reload_changed(buf)
  if not M.any(buf) then buf_utils.reload_changed(buf) end
end

---@return integer pending hunks in loaded buffers
local function pending_count()
  local n = 0
  for buf in pairs(bufs) do
    if vim.api.nvim_buf_is_loaded(buf) then n = n + #pending_in(buf) end
  end
  return n
end

local function redraw_count()
  local n = pending_count()
  if n == counted then return end
  counted = n
  pcall(vim.cmd.redrawstatus, { bang = true })
end

---@param rows integer[] sorted, distinct
---@param row  integer
---@param dir  1 | -1
---@return integer?
local function step(rows, row, dir)
  if dir > 0 then
    for _, r in ipairs(rows) do
      if r > row then return r end
    end
    return vim.o.wrapscan and rows[1] or nil
  end
  for i = #rows, 1, -1 do
    if rows[i] < row then return rows[i] end
  end
  return vim.o.wrapscan and rows[#rows] or nil
end

---@param dir 1 | -1
local function jump(dir)
  local rows, seen = {}, {}
  for _, t in ipairs(placed_in(vim.api.nvim_get_current_buf())) do
    if not seen[t.top] then table.insert(rows, t.top) end
    seen[t.top] = true
  end
  table.sort(rows)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  for _ = 1, vim.v.count1 do
    row = step(rows, row, dir) or row
  end
  vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
end

---@param buf integer
---@return agent.gen.KeyMap[]
local function keymaps(buf)
  local keys = config.generate.keys
  ---@param fn fun(buf: integer)
  ---@return fun()
  local function current(fn) return function () fn(buf) end end
  return {
    { lhs = keys.accept, rhs = current(M.accept), desc = "agent: accept hunk" },
    { lhs = keys.decline, rhs = current(M.decline), desc = "agent: decline hunk" },
    { lhs = keys.next, rhs = function () jump(1) end, desc = "agent: next hunk" },
    { lhs = keys.prev, rhs = function () jump(-1) end, desc = "agent: previous hunk" }
  }
end

--- The keys are only there along with hunks.
---@param buf    integer
---@param record agent.gen.BufHunks
---@param wanted boolean
local function set_keys(buf, record, wanted)
  if wanted == (record.saved ~= nil) then return end
  if record.saved then pcall(util.restore_keys, buf, record.saved) end
  record.saved = wanted and util.map_keys(buf, keymaps(buf)) or nil
end

--- Draws the hunks there are at this undo state where they are, and no others.
---@param buf integer
local function redraw(buf)
  local record = bufs[buf]
  if not record then return end
  local placed, now = placed_in(buf), {}
  for _, t in ipairs(placed) do
    local h = t.hunk
    local was = record.drawn[h]
    local touched = record.touched == "all" or record.touched[h]
    now[h] = was and not (touched and not decor.fits(t, was)) and was or decor.draw(t, record.hinted == h, was)
  end
  for h, was in pairs(record.drawn) do
    if not now[h] then decor.clear(buf, was) end
  end
  record.drawn, record.touched = now, {}
  set_keys(buf, record, #placed > 0)
end

---@param buf integer
local function release(buf)
  local record = bufs[buf]
  bufs[buf] = nil
  record.timeline:stop()
  pcall(vim.api.nvim_del_augroup_by_id, record.group)
  if vim.api.nvim_buf_is_valid(buf) then set_keys(buf, record, false) end
end

--- A buffer is let go once no undo state it can come back to has a hunk.
local function refresh()
  local touched = dirty
  dirty = {}
  for buf in pairs(touched) do
    redraw(buf)
    refresh_hint(buf)
    if bufs[buf] and not bufs[buf].timeline:any(has_open) then release(buf) end
  end
  redraw_count()
end

--- Hunks change in batches, such as a merge, so the hint and the count are
--- worked out once after them. Entering a buffer restores its cursor only
--- after BufEnter, so that waits too.
---@param buf integer
local function touch(buf)
  if next(dirty) == nil then vim.schedule(refresh) end
  dirty[buf] = true
end

---@param buf   integer
---@param first integer
---@param stop  integer exclusive
---@return string[]
local function lines(buf, first, stop)
  return vim.api.nvim_buf_get_lines(buf, first, stop, false)
end

---@param buf        integer
---@param provenance agent.gen.Provenance
---@return agent.gen.Origin
local function origin_of(buf, provenance)
  if vim.bo[buf].buftype ~= "" or vim.api.nvim_buf_get_name(buf) == "" then return "scratch" end
  if provenance == "created" then return "created" end
  if vim.bo[buf].modified then return "unsaved" end
  if not vim.uv.fs_stat(vim.api.nvim_buf_get_name(buf)) then return "unwritten" end
  return "saved"
end

---@param buf integer
---@return agent.gen.Stamp
local function stamp(buf)
  local st = vim.uv.fs_stat(vim.api.nvim_buf_get_name(buf))
  if not st then return "absent" end
  return ("%d.%09d:%d"):format(st.mtime.sec, st.mtime.nsec, st.size)
end

--- The Vim error without the Lua location and traceback around it.
---@param err any
---@return string
local function vim_error(err)
  local first = tostring(err):gsub("\n.*", "")
  return first:match("Vim%b():(.*)$") or first:match("(E%d+:.*)$") or first:match("^.*%.lua:%d+: (.*)$") or first
end

--- `:write` rather than an API write, so the user's BufWritePre and
--- BufWritePost hooks run, the one creating a new file's directory too. A
--- file changed on disk is left alone, as `:write` would stop to ask.
---@param buf  integer
---@param disk agent.gen.Stamp
---@return string? err
local function write(buf, disk)
  if not vim.bo[buf].modified then return nil end
  local name = util.buf_name(buf)
  if stamp(buf) ~= disk then
    notify.warn(("%s changed on disk, not saved"):format(name))
    return nil
  end
  local ok, err = vim.api.nvim_buf_call(buf, function () return pcall(vim.cmd --[[@as fun(cmd: string)]], "silent write") end)
  return not ok and ("couldn't save %s: %s"):format(name, vim_error(err)) or nil
end

--- Windows showing it move to another buffer first, so wiping it closes none.
---@param buf integer
local function discard(buf)
  local blank
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local alt = vim.api.nvim_win_call(win, function () return vim.fn.bufnr("#") end)
    if not (alt > 0 and alt ~= buf and vim.bo[alt].buflisted) then
      blank = blank or vim.api.nvim_create_buf(true, false)
      alt = blank
    end
    vim.api.nvim_win_set_buf(win, alt)
  end
  vim.api.nvim_buf_delete(buf, { force = true })
end

---@param buf integer
local function report_unsaved(buf)
  if not vim.bo[buf].modified then return end
  notify.info(("%s had unsaved edits before claude touched it, so it wasn't saved"):format(util.buf_name(buf)))
end

--- Empty again, as before the run, so there is still nothing to write.
---@param buf integer
local function leave_unwritten(buf)
  vim.bo[buf].modified = false
end

---@param buf    integer
---@param record agent.gen.BufHunks
---@return string? err
local function save(buf, record)
  local origin = record.origin
  if origin == "scratch" then return nil end
  if origin == "unsaved" then
    report_unsaved(buf)
  elseif origin == "created" and util.is_empty(buf) then
    discard(buf)
  elseif origin == "unwritten" and util.is_empty(buf) then
    leave_unwritten(buf)
  else
    -- What the user typed while hunks were pending is written too, so the file ends up as the screen shows it.
    return write(buf, record.disk)
  end
end

--- Saves the buffer once its last hunk is resolved, never before.
---@param buf integer
---@return string? err
local function resolved(buf)
  redraw(buf)
  local record = bufs[buf]
  if not record or #open_in(buf) > 0 then return nil end
  return save(buf, record)
end

---@param buf integer
---@return agent.gen.Hunk?
local function pending_under_cursor(buf)
  local here = pending_at_cursor(buf)
  if here.kind == "none" then
    notify.info(NONE_HERE)
    return nil
  end
  if here.kind == "writing" then
    notify.info(STILL_WRITING)
    return nil
  end
  return here.placed.hunk
end

---@param t agent.gen.Placed
local function decline(t)
  local buf = t.hunk.buf
  local was = open_in(buf)
  vim.api.nvim_buf_set_lines(buf, t.first, t.stop, false, t.original)
  set_spans(spans.swap(was, { t.hunk }, nil, #t.original - (t.stop - t.first)), bufs[buf].timeline:state())
end

--- Unloaded or reloaded: the text the hunks marked is gone, the buffer
--- may stay, and Neovim keeps its marks and maps, so they go here. After a
--- reload the buffer is loaded again right away.
---@param buf integer
local function forget(buf)
  if not bufs[buf] then return end
  local count = #open_in(buf)
  decor.clear_buf(buf)
  release(buf)
  touch(buf)
  if count == 0 then return end
  vim.schedule(function ()
    if not vim.api.nvim_buf_is_loaded(buf) then return end
    notify.warn(("%s was reloaded, which dropped its %d pending hunk%s"):format(util.buf_name(buf), count, count == 1 and "" or "s"))
  end)
end

--- What the user wrote is on disk, so it is theirs to keep.
---@param buf integer
local function written(buf)
  local record = bufs[buf]
  if not record then return end
  record.disk = stamp(buf)
  if record.origin ~= "scratch" then record.origin = "saved" end
end

--- Closing the buffer drops its hunks as they are, as if accepted. Reloading
--- it drops them too. The hint follows the cursor, and only while the buffer
--- is the current one.
---@param buf integer
---@return agent.gen.BufHunks
local function hold(buf)
  local group = vim.api.nvim_create_augroup("agent_generate_hunks_" .. buf, { clear = true })
  ---@param events vim.api.keyset.events | vim.api.keyset.events[]
  ---@param fn     fun(buf: integer)
  local function on(events, fn)
    vim.api.nvim_create_autocmd(events, { group = group, buffer = buf, callback = function () fn(buf) end })
  end
  on({ "BufUnload", "BufReadPost" }, forget)
  on("BufWritePost", written)
  on({ "TextChanged", "TextChangedI", "TextChangedP" }, redraw)
  on({ "CursorMoved", "CursorMovedI" }, refresh_hint)
  on({ "BufEnter", "WinEnter" }, touch)
  on({ "BufLeave", "WinLeave" }, hide_hint)
  local record ---@type agent.gen.BufHunks
  record = {
    timeline = timeline.start(buf, {}, {
      unseen = function (near) return near or {} end,
      jumped = function ()
        record.touched = "all"
        touch(buf)
      end,
      carry = function (held, edit)
        local touched, was = record.touched, spans.absolute(held)
        if touched ~= "all" then
          for _, t in ipairs(was) do
            if t.first <= edit.first + #edit.old and edit.first <= t.stop then touched[t.hunk] = true end
          end
        end
        return edit.lined and held or spans.relative(spans.carry(buf, only_open(was), edit), held)
      end
    }),
    origin = "scratch",
    disk = "absent",
    group = group,
    drawn = {},
    touched = {}
  }
  bufs[buf] = record
  return record
end

--- The pending hunks that rows `first`..`stop` overlap, merged with them.
--- Nothing changes until the claim is made into a writing hunk. Refused
--- when the rows overlap a hunk another reply is still writing, or, for
--- rows that may end up deleted, touch it.
---@param buf   integer
---@param first integer
---@param stop  integer exclusive
---@return agent.gen.Claim? claim
---@return string? err
local function claim(buf, first, stop)
  local taken = {}
  for _, t in ipairs(open_in(buf)) do
    local overlaps = spans.overlaps(t, first, stop)
    if t.hunk.state == "writing" and (overlaps or (first < stop and spans.touches(t, first, stop))) then
      return nil, ("lines %d-%d are being written by another reply"):format(t.first + 1, t.stop)
    end
    if overlaps then table.insert(taken, t) end
  end
  local none = util.has_no_lines(buf)
  return spans.merge(taken, first, stop, function (a, b) return none and {} or lines(buf, a, b) end)
end

--- Runs `apply` over the claimed rows and holds what it leaves there.
---@param buf        integer
---@param c          agent.gen.Claim
---@param provenance agent.gen.Provenance
---@param note?      string
---@param apply      fun()
---@return agent.gen.Hunk
local function start_writing(buf, c, provenance, note, apply)
  local was = open_in(buf)
  local origin = #was == 0 and origin_of(buf, provenance) or nil
  local rows = vim.api.nvim_buf_line_count(buf)
  apply()
  local added = vim.api.nvim_buf_line_count(buf) - rows
  local record = bufs[buf] or hold(buf)
  if origin then record.origin, record.disk = origin, stamp(buf) end
  ---@type agent.gen.Hunk
  local h = { state = "writing", buf = buf }
  if note then table.insert(c.notes, note) end
  set_spans(spans.put(was, c, h, added), record.timeline:state())
  touch(buf)
  return h
end

--- Marks `count` rows from `first` as being written as they are. Pending
--- hunks they overlap are merged into it, keeping the earliest original.
---@param buf        integer
---@param first      integer 0-based
---@param count      integer
---@param provenance agent.gen.Provenance
---@param note?      string why, from the block's header
---@return agent.gen.Hunk? hunk, string? err
function M.open(buf, first, count, provenance, note)
  local c, err = claim(buf, first, first + count)
  if not c then return nil, err end
  local was = open_in(buf)
  local h = start_writing(buf, c, provenance, note, function () end)
  h.opened = { state = bufs[buf].timeline:state(), spans = was }
  return h
end

--- Like `open`, but runs `apply` first, which changes `count` rows from
--- `first` (none: it inserts before `first`) and no others.
---@param buf        integer
---@param first      integer 0-based
---@param count      integer
---@param provenance agent.gen.Provenance
---@param note?      string
---@param apply      fun()
---@return agent.gen.Hunk? hunk, string? err
function M.change(buf, first, count, provenance, note, apply)
  local c, err = claim(buf, first, first + count)
  if not c then return nil, err end
  return start_writing(buf, c, provenance, note, apply)
end

--- Only text written into its rows can be declined along with it.
---@param h   agent.gen.Hunk
---@param row integer 0-based
---@return boolean whether the row is one of the hunk's at this undo state
function M.has_row(h, row)
  return vim.iter(open_in(h.buf)):any(function (t) return t.hunk == h and t.first <= row and row < t.stop end)
end

--- Call after each write into the hunk's rows.
---@param h agent.gen.Hunk
function M.wrote(h)
  local opened, line = h.opened, bufs[h.buf].timeline
  h.opened = nil
  if opened and opened.state ~= line:state() then set_spans(opened.spans, opened.state) end
end

---@param h agent.gen.Hunk
function M.settle(h)
  h.state, h.opened = "pending", nil
  local record = bufs[h.buf]
  if not record then return end
  if record.touched ~= "all" then record.touched[h] = true end
  redraw(h.buf)
  touch(h.buf)
end

--- For a block that wrote nothing: `remove` deletes the empty row it was
--- given unless the user already did, and the hunk keeps only what it took
--- in besides. Pending hunks touching a
--- deletion join it, as nothing would tell which side of them its lines went
--- back to. Undoing only the removal leaves the hunk over the empty row.
---@param h      agent.gen.Hunk
---@param remove fun()
function M.settle_removed(h, remove)
  local buf = h.buf
  remove()
  M.settle(h)
  local gap = place_of(h)
  if not gap or gap.first < gap.stop then return end
  local was = open_in(buf)
  local taken = vim.tbl_filter(function (t)
    return t.hunk.state ~= "writing" and spans.touches(t, gap.first, gap.first)
  end, was)
  if #taken == 1 then return end
  local c = spans.merge(taken, gap.first, gap.first, function (a, b) return lines(buf, a, b) end)
  set_spans(spans.put(was, c, { state = "pending", buf = buf }, 0), bufs[buf].timeline:state())
  redraw(buf)
end

---@return integer[] loaded buffers holding hunks
local function held()
  local out = {}
  for buf in pairs(bufs) do
    if vim.api.nvim_buf_is_loaded(buf) and #open_in(buf) > 0 then table.insert(out, buf) end
  end
  table.sort(out)
  return out
end

---@return agent.gen.Placed[] every pending hunk in loaded buffers, by buffer then position
function M.all()
  local out = {}
  for _, buf in ipairs(held()) do vim.list_extend(out, M.pending(buf)) end
  return out
end

---@alias agent.gen.Verb "accept" | "decline"

---@param todo agent.gen.Placed[]
local function accept_each(todo)
  for _, t in ipairs(todo) do t.hunk.state = "accepted" end
end

--- The ones with lines to put back go first, as a buffer that runs out of lines gets an empty one.
---@param todo agent.gen.Placed[]
local function decline_each(todo)
  local adds, rest = {}, {}
  for _, t in ipairs(todo) do table.insert(#t.original == 0 and adds or rest, t.hunk) end
  for _, h in ipairs(vim.list_extend(rest, adds)) do
    local t = place_of(h)
    if t then decline(t) end
  end
end

--- Whatever fails on the way, an autocmd or a window that won't let go of
--- the buffer say, comes back as `err`.
---@param buf  integer
---@param todo agent.gen.Placed[]
---@param verb agent.gen.Verb
---@return string? err
local function resolve(buf, todo, verb)
  local name = util.buf_name(buf)
  local unsaved
  touch(buf)
  local ok, err = pcall(function ()
    if verb == "accept" then accept_each(todo) else decline_each(todo) end
    unsaved = resolved(buf)
  end)
  if ok then return unsaved end
  return ("couldn't %s %s: %s"):format(verb, name, vim_error(err))
end

--- A picker holds hunks across refreshes, so one resolved meanwhile (or
--- merged away) is ignored rather than acted on twice.
---@param h    agent.gen.Hunk
---@param verb agent.gen.Verb
local function resolve_one(h, verb)
  local todo = vim.tbl_filter(function (t) return t.hunk == h end, M.pending(h.buf))
  if #todo == 0 then return end
  local err = resolve(h.buf, todo, verb)
  if err then notify.error(err) end
end

---@param h agent.gen.Hunk
function M.accept_hunk(h)
  resolve_one(h, "accept")
end

---@param h agent.gen.Hunk
function M.decline_hunk(h)
  resolve_one(h, "decline")
end

---@param placed agent.gen.Placed[]
---@param row    integer 0-based
---@return boolean
function M.covers(placed, row)
  for _, t in ipairs(placed) do
    if holds(t, row) then return true end
  end
  return false
end

---@param buf integer
function M.accept(buf)
  local h = pending_under_cursor(buf)
  if h then M.accept_hunk(h) end
end

--- Puts the original lines back, dropping any edits made inside the hunk.
---@param buf integer
function M.decline(buf)
  local h = pending_under_cursor(buf)
  if h then M.decline_hunk(h) end
end

---@param writing integer
local function report_writing(writing)
  if writing > 0 then notify.info(("%d hunk%s still being written"):format(writing, writing == 1 and "" or "s")) end
end

---@param verb agent.gen.Verb
local function resolve_everywhere(verb)
  local buffers = held()
  if #buffers == 0 then
    notify.info(NOTHING_PENDING)
    return
  end
  local writing, errs = 0, {}
  for _, buf in ipairs(buffers) do
    local todo = M.pending(buf)
    writing = writing + #open_in(buf) - #todo
    local err = resolve(buf, todo, verb)
    if err then table.insert(errs, err) end
  end
  report_writing(writing)
  if #errs > 0 then notify.error(table.concat(errs, "\n")) end
end

--- Every pending hunk in every loaded buffer, saving each buffer left with none.
function M.accept_all()
  resolve_everywhere("accept")
end

function M.decline_all()
  resolve_everywhere("decline")
end

---@param buf integer
---@return agent.gen.Placed? the pending hunk under the cursor, quietly
function M.under_cursor(buf)
  local here = pending_at_cursor(buf)
  if here.kind == "pending" then return here.placed end
end

---@return string `±N` for N pending hunks in loaded buffers, empty with none
function M.statusline()
  local n = pending_count()
  return n > 0 and ("±%d"):format(n) or ""
end

return M
