local config = require("agent.config")
local decor = require("agent.generate.decor")
local util = require("agent.generate.util")
local notify = require("utils.notify").with_title("agent")

--- Code Claude wrote that the user hasn't accepted or declined yet, per
--- buffer. A hunk outlives the run that wrote it.
---@class AgentGenerateHunks
local M = {}

local NS = decor.HUNKS
local NONE_HERE = "no pending hunk under the cursor"
local STILL_WRITING = "claude is still writing this hunk"
local NOTHING_PENDING = "no pending changes"

--- Its mark covers whole rows, from its start row up to, not including, its
--- end row. The start stays put while the block streams in there. `seq` is
--- nil until its first write, unless it took in pending hunks.
---@class agent.gen.WritingHunk
---@field kind     "writing"
---@field buf      integer
---@field id       integer extmark id in NS
---@field original string[] the lines it replaced, as they were before any pending hunk it took in
---@field seq?     integer
---@field notes    string[] why, from the headers of its block and the hunks it took in

--- Like a writing hunk's, but text inserted at its edges stays outside it.
--- `seq` is the undo state of its earliest write: while the buffer's undo
--- state descends from it, some of its text is still there.
---@class agent.gen.LinesHunk : agent.gen.LinesDecor
---@field kind     "lines"
---@field buf      integer
---@field id       integer
---@field original string[]
---@field seq      integer
---@field notes    string[]

--- Removed lines, with nothing in their place. The mark is a gap point.
---@class agent.gen.DeletionHunk
---@field kind     "deletion"
---@field buf      integer
---@field id       integer
---@field original string[]
---@field seq      integer
---@field edge     "above" | "below"
---@field notes    string[]

---@alias agent.gen.PendingHunk agent.gen.LinesHunk | agent.gen.DeletionHunk
---@alias agent.gen.Hunk agent.gen.WritingHunk | agent.gen.PendingHunk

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
---@field hunks table<integer, agent.gen.Hunk> by extmark id
---@field origin agent.gen.Origin
---@field disk agent.gen.Stamp when the first hunk came, or the user last wrote it
---@field saved table<string, table> the user's own maps on our keys
---@field group integer
---@field seen? integer the undo state hunks were last checked against
---@field hinted? agent.gen.PendingHunk the one under the cursor, showing the key hint

---@type table<integer, agent.gen.BufHunks>
local bufs = {}
---@type table<integer, true> buffers whose hint may be out of date, until the next refresh
local dirty = {}
--- What the statuslines last showed, so they are only redrawn when it changes.
local drawn = 0

--- Where a hunk is, 0-based. `first` to `stop` (exclusive) are the rows it
--- holds: equal for one that only removed lines, which sits between rows
--- `first - 1` and `first`. `top` to `bottom` are the rows the cursor finds
--- it on.
---@class agent.gen.Placed
---@field hunk   agent.gen.WritingHunk | agent.gen.LinesHunk | agent.gen.DeletionHunk
---@field first  integer
---@field stop   integer
---@field top    integer
---@field bottom integer

---@class agent.gen.PendingPlaced : agent.gen.Placed
---@field hunk agent.gen.PendingHunk

---@param h agent.gen.Hunk
---@return TypeGuard<agent.gen.PendingHunk>
local function is_pending(h)
  return h.kind == "lines" or h.kind == "deletion"
end

--- Lines replacing a hunk's from its first row push its start past them
--- while its end stays, so a start below the end still spans them.
---@param h agent.gen.WritingHunk | agent.gen.LinesHunk
---@return integer first, integer stop
local function line_span(h)
  local m = vim.api.nvim_buf_get_extmark_by_id(h.buf, NS, h.id, { details = true })
  local first, d = m[1], assert(m[3])
  local end_row = assert(d.end_row)
  local stop = (d.end_col or 0) > 0 and end_row + 1 or end_row
  if stop < first then return stop, first end
  return first, stop
end

---@param h agent.gen.WritingHunk | agent.gen.LinesHunk | agent.gen.DeletionHunk
---@return integer first, integer stop
local function span(h)
  if h.kind == "deletion" then
    local before = util.gap_before(h.edge, vim.api.nvim_buf_get_extmark_by_id(h.buf, NS, h.id, {})[1])
    return before, before
  end
  return line_span(h)
end

---@param a { first: integer, stop: integer }
---@param b { first: integer, stop: integer }
---@return boolean
local function before(a, b)
  if a.first ~= b.first then return a.first < b.first end
  return a.stop < b.stop
end

---@param buf integer
---@return agent.gen.Placed[] by position, a deletion before the rows below it
local function sorted(buf)
  local record = bufs[buf]
  if not record then return {} end
  local last = vim.api.nvim_buf_line_count(buf) - 1
  local out = {}
  for _, h in pairs(record.hunks) do
    local first, stop = span(h)
    local top = math.min(first, last)
    table.insert(out, { hunk = h, first = first, stop = stop, top = top, bottom = stop > first and stop - 1 or top })
  end
  table.sort(out, before)
  return out
end

---@param t   agent.gen.Placed
---@param row integer 0-based
---@return boolean
local function holds(t, row)
  return t.top <= row and row <= t.bottom
end

---@param buf integer
---@return { kind: "none" } | { kind: "writing" } | { kind: "pending", placed: agent.gen.PendingPlaced }
local function pending_at_cursor(buf)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  for _, t in ipairs(sorted(buf)) do
    if holds(t, row) then
      if t.hunk.kind == "writing" then return { kind = "writing" } end
      return { kind = "pending", placed = t --[[@as agent.gen.PendingPlaced]] }
    end
  end
  return { kind = "none" }
end

---@param record agent.gen.BufHunks
---@param h?     agent.gen.PendingHunk
local function set_hint(record, h)
  local was = record.hinted
  if h == was then return end
  record.hinted = h
  if was and record.hunks[was.id] == was then decor.draw(was, false) end
  if h then decor.draw(h, true) end
end

---@param buf integer
local function refresh_hint(buf)
  local record = bufs[buf]
  if not record then return end
  local here = vim.api.nvim_get_current_buf() == buf and pending_at_cursor(buf) or { kind = "none" }
  set_hint(record, here.kind == "pending" and here.placed.hunk or nil)
end

---@param buf integer
local function hide_hint(buf)
  local record = bufs[buf]
  if not record then return end
  set_hint(record, nil)
end

---@return integer pending hunks in loaded buffers
local function pending_count()
  local n = 0
  for buf, record in pairs(bufs) do
    if vim.api.nvim_buf_is_loaded(buf) then
      for _, h in pairs(record.hunks) do
        if is_pending(h) then n = n + 1 end
      end
    end
  end
  return n
end

local function redraw_count()
  local n = pending_count()
  if n == drawn then return end
  drawn = n
  pcall(vim.cmd.redrawstatus, { bang = true })
end

local function refresh()
  local touched = dirty
  dirty = {}
  for buf in pairs(touched) do refresh_hint(buf) end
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

---@param h agent.gen.Hunk
local function register(h)
  bufs[h.buf].hunks[h.id] = h
  touch(h.buf)
end

---@param h agent.gen.Hunk
local function unregister(h)
  decor.clear(h)
  bufs[h.buf].hunks[h.id] = nil
  touch(h.buf)
end

---@param a? integer
---@param b  integer
---@return integer
local function earliest(a, b)
  return a and math.min(a, b) or b
end

--- Whether a change to rows `first`..`stop` (exclusive; equal for lines
--- inserted before `first`) takes in the hunk at `h0`..`h1`. Lines inserted
--- right above or below a hunk stay apart. Removed lines touching the change
--- join it, as nothing would tell which side of it they went back to.
---@param h0    integer
---@param h1    integer
---@param first integer
---@param stop  integer
---@return boolean
local function overlaps(h0, h1, first, stop)
  if h0 == h1 and first == stop then return h0 == first end
  if h0 == h1 then return first <= h0 and h0 <= stop end
  if first == stop then return h0 < first and first < h1 end
  return h0 < stop and first < h1
end

---@param buf  integer
---@param from integer
---@param to   integer exclusive
---@return string[]
local function lines(buf, from, to)
  if to <= from then return {} end
  return vim.api.nvim_buf_get_lines(buf, from, to, false)
end

---@param buf integer
---@return integer
local function change_number(buf)
  return vim.api.nvim_buf_call(buf, vim.fn.changenr)
end

---@param buf integer
local function release(buf)
  local record = bufs[buf]
  bufs[buf] = nil
  pcall(vim.api.nvim_del_augroup_by_id, record.group)
  pcall(util.restore_keys, buf, record.saved)
end

---@param buf integer
---@return agent.gen.BufHunks? record its record, once it has no hunks left and is let go
local function release_if_empty(buf)
  local record = bufs[buf]
  if not record or next(record.hunks) ~= nil then return nil end
  release(buf)
  return record
end

--- Undo took its text away, so nothing was resolved and nothing is saved.
---@param h agent.gen.Hunk
local function drop(h)
  unregister(h)
  release_if_empty(h.buf)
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
  return first:match("Vim%b():(.*)$") or first:match("(E%d+:.*)$") or first
end

--- `:write` rather than an API write, so the user's BufWritePre and
--- BufWritePost hooks run, the one creating a new file's directory too. A
--- file changed on disk is left alone, as `:write` would stop to ask.
---@param buf  integer
---@param disk agent.gen.Stamp
local function write(buf, disk)
  if not vim.bo[buf].modified then return end
  local name = util.buf_name(buf)
  if stamp(buf) ~= disk then
    notify.warn(("%s changed on disk, not saved"):format(name))
    return
  end
  local ok, err = vim.api.nvim_buf_call(buf, function () return pcall(vim.cmd --[[@as fun(cmd: string)]], "silent write") end)
  if not ok then notify.error(("couldn't save %s: %s"):format(name, vim_error(err))) end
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
local function save(buf, record)
  local origin = record.origin
  if origin == "scratch" then return end
  if origin == "unsaved" then
    report_unsaved(buf)
  elseif origin == "created" and util.is_empty(buf) then
    discard(buf)
  elseif origin == "unwritten" and util.is_empty(buf) then
    leave_unwritten(buf)
  else
    -- What the user typed while hunks were pending is written too, so the file ends up as the screen shows it.
    write(buf, record.disk)
  end
end

--- Saves the buffer once its last hunk is resolved, never before.
---@param buf integer
local function resolved(buf)
  local record = release_if_empty(buf)
  if record then save(buf, record) end
end

--- The undo states the current one descends from, itself included. A state
--- older than every one undo still keeps can't be undone any more, so it
--- counts as one of them.
---@param buf integer
---@return fun(seq: integer): boolean
local function undo_ancestry(buf)
  local tree = vim.fn.undotree(buf)
  local parent, oldest = {}, math.huge
  ---@param entries vim.fn.undotree.entry[]
  ---@param above   integer the state they come after
  local function walk(entries, above)
    for _, e in ipairs(entries) do
      oldest = math.min(oldest, e.seq)
      parent[e.seq] = above
      if e.alt then walk(e.alt, above) end
      above = e.seq
    end
  end
  walk(tree.entries, 0)
  local path = {}
  local seq = tree.seq_cur
  while seq and seq ~= 0 do
    path[seq] = true
    seq = parent[seq]
  end
  return function (s) return path[s] or s < oldest end
end

--- Undo, :earlier, g- and the like take a hunk's text away when they leave
--- the state of its earliest write. A redo doesn't bring the hunk back.
---@param buf integer
local function drop_undone(buf)
  local record = bufs[buf]
  if not record then return end
  local now = change_number(buf)
  if record.seen == now then return end
  record.seen = now
  local live = undo_ancestry(buf)
  for _, h in pairs(record.hunks) do
    if is_pending(h) and not live(h.seq) then drop(h) end
  end
end

---@param h agent.gen.Hunk
---@return boolean
local function registered(h)
  local record = bufs[h.buf]
  return record ~= nil and record.hunks[h.id] == h
end

---@param buf integer
---@return agent.gen.PendingHunk?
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

--- In place, so callers holding the record (decline_all's bottom-up list)
--- keep a live one.
---@param h      agent.gen.DeletionHunk
---@param gap    integer the row its lines were above
---@param hinted boolean
local function move_deletion(h, gap, hinted)
  local point = util.gap_point(h.buf, gap)
  decor.deletion(h.buf, h.id, point, h.original, h.notes, hinted)
  h.edge = point.edge
end

---@param buf      integer
---@param gap      integer
---@param original string[]
---@param seq      integer
---@param notes    string[]
---@param id       integer
local function put_deletion(buf, gap, original, seq, notes, id)
  local point = util.gap_point(buf, gap)
  decor.deletion(buf, id, point, original, notes, false)
  register({ kind = "deletion", buf = buf, id = id, original = original, seq = seq, edge = point.edge, notes = notes })
end

--- A deletion's point can't follow replaced lines next to it: at the end
--- of them it would collapse to their start. So each one is put back where
--- arithmetic says, the ones at or below the replaced rows moving with them.
--- The rows are worked out before the buffer changes, so a refused change
--- leaves everything as it was.
---@param h agent.gen.PendingHunk
local function decline(h)
  local first, stop = span(h)
  local added = #h.original - (stop - first)
  local moves = {}
  for _, t in ipairs(sorted(h.buf)) do
    local n = t.hunk
    if n.id ~= h.id and n.kind == "deletion" then
      table.insert(moves, { hunk = n, gap = t.first >= stop and t.first + added or t.first })
    end
  end
  local record = bufs[h.buf]
  vim.api.nvim_buf_set_lines(h.buf, first, stop, false, h.original)
  unregister(h)
  for _, m in ipairs(moves) do move_deletion(m.hunk, m.gap, record.hinted == m.hunk) end
end

--- Bottom up, so declining one never moves the rows of the next.
---@param buf integer
---@param fn  fun(h: agent.gen.PendingHunk)
---@return integer writing the hunks skipped as still being written
local function each_pending(buf, fn)
  local writing = 0
  local placed = sorted(buf)
  for i = #placed, 1, -1 do
    local h = placed[i].hunk
    if h.kind == "writing" then writing = writing + 1 else fn(h) end
  end
  return writing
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
  for _, t in ipairs(sorted(vim.api.nvim_get_current_buf())) do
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

--- Unloaded or reloaded: the text the hunks marked is gone, the buffer
--- may stay, and Neovim keeps its marks and maps, so they go here.
---@param buf integer
local function forget(buf)
  if not bufs[buf] then return end
  decor.clear_buf(buf)
  release(buf)
  touch(buf)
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
---@param buf    integer
---@param origin agent.gen.Origin
---@return agent.gen.BufHunks
local function hold(buf, origin)
  local group = vim.api.nvim_create_augroup("agent_generate_hunks_" .. buf, { clear = true })
  ---@param events vim.api.keyset.events | vim.api.keyset.events[]
  ---@param fn     fun(buf: integer)
  local function on(events, fn)
    vim.api.nvim_create_autocmd(events, { group = group, buffer = buf, callback = function () fn(buf) end })
  end
  on({ "BufUnload", "BufReadPost" }, forget)
  on("BufWritePost", written)
  on({ "TextChanged", "TextChangedI", "TextChangedP" }, drop_undone)
  on({ "CursorMoved", "CursorMovedI" }, refresh_hint)
  on({ "BufEnter", "WinEnter" }, touch)
  on({ "BufLeave", "WinLeave" }, hide_hint)
  ---@type agent.gen.BufHunks
  local record = {
    hunks = {},
    origin = origin,
    disk = stamp(buf),
    saved = util.map_keys(buf, keymaps(buf)),
    group = group
  }
  bufs[buf] = record
  return record
end

--- Rows `from`..`to` and the hunks in them, as one hunk would hold them.
---@class agent.gen.Claim
---@field from     integer
---@field to       integer
---@field original string[] what the rows held before any of the hunks
---@field seq?     integer the earliest write among the hunks
---@field notes    string[] the hunks', by position
---@field taken    agent.gen.Hunk[]

---@param buf    integer
---@param placed agent.gen.Placed[] sorted
---@param from   integer
---@param to     integer
---@return agent.gen.Claim
local function merge(buf, placed, from, to)
  for _, t in ipairs(placed) do
    from, to = math.min(from, t.first), math.max(to, t.stop)
  end
  local original, row, seq, notes, taken = {}, from, nil, {}, {}
  for _, t in ipairs(placed) do
    vim.list_extend(original, lines(buf, row, t.first))
    vim.list_extend(original, t.hunk.original)
    row = math.max(row, t.stop)
    if t.hunk.seq then seq = earliest(seq, t.hunk.seq) end
    vim.list_extend(notes, t.hunk.notes)
    table.insert(taken, t.hunk)
  end
  vim.list_extend(original, lines(buf, row, to))
  return { from = from, to = to, original = original, seq = seq, notes = notes, taken = taken }
end

---@param t     agent.gen.Placed
---@param first integer
---@param stop  integer
---@return boolean
local function touches(t, first, stop)
  return t.first == stop or t.stop == first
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
  local placed = sorted(buf)
  for _, t in ipairs(placed) do
    if t.hunk.kind == "writing" and (overlaps(t.first, t.stop, first, stop) or (first < stop and touches(t, first, stop))) then
      return nil, ("lines %d-%d are being written by another reply"):format(t.first + 1, t.stop)
    end
  end
  local taken = vim.tbl_filter(function (t) return overlaps(t.first, t.stop, first, stop) end, placed)
  return merge(buf, taken, first, stop)
end

---@param buf        integer
---@param provenance agent.gen.Provenance
---@return agent.gen.Origin
local function origin_before_run(buf, provenance)
  local record = bufs[buf]
  return record and record.origin or origin_of(buf, provenance)
end

---@param buf    integer
---@param c      agent.gen.Claim
---@param added  integer lines the change added to the buffer
---@param note?  string
---@param origin agent.gen.Origin
---@return agent.gen.WritingHunk
local function start_writing(buf, c, added, note, origin)
  for _, h in ipairs(c.taken) do unregister(h) end
  if not bufs[buf] then hold(buf, origin) end
  local id = decor.writing(buf, c.from, c.to + added, c.original)
  ---@type agent.gen.WritingHunk
  local h = { kind = "writing", buf = buf, id = id, original = c.original, seq = c.seq, notes = c.notes }
  if note then table.insert(h.notes, note) end
  register(h)
  return h
end

--- Marks `count` rows from `first` as being written as they are. Pending
--- hunks they overlap are merged into it, keeping the earliest original.
---@param buf        integer
---@param first      integer 0-based
---@param count      integer
---@param provenance agent.gen.Provenance
---@param note?      string why, from the block's header
---@return agent.gen.WritingHunk? hunk, string? err
function M.open(buf, first, count, provenance, note)
  local c, err = claim(buf, first, first + count)
  if not c then return nil, err end
  return start_writing(buf, c, 0, note, origin_before_run(buf, provenance))
end

--- Like `open`, but runs `apply` first, which changes `count` rows from
--- `first` (none: it inserts before `first`) and no others.
---@param buf        integer
---@param first      integer 0-based
---@param count      integer
---@param provenance agent.gen.Provenance
---@param note?      string
---@param apply      fun()
---@return agent.gen.WritingHunk? hunk, string? err
function M.change(buf, first, count, provenance, note, apply)
  local c, err = claim(buf, first, first + count)
  if not c then return nil, err end
  local origin = origin_before_run(buf, provenance)
  local rows = vim.api.nvim_buf_line_count(buf)
  apply()
  c.seq = earliest(c.seq, change_number(buf))
  return start_writing(buf, c, vim.api.nvim_buf_line_count(buf) - rows, note, origin)
end

--- Call after each write into the hunk's rows.
---@param h agent.gen.WritingHunk
function M.wrote(h)
  if registered(h) and not h.seq then h.seq = change_number(h.buf) end
end

---@param h agent.gen.WritingHunk
---@return integer
local function seq_of(h)
  return h.seq or change_number(h.buf)
end

---@param h        agent.gen.Hunk the one whose mark it takes over
---@param first    integer
---@param stop     integer
---@param original string[]
---@param seq      integer
---@param notes    string[]
local function put_lines(h, first, stop, original, seq, notes)
  local marks = decor.lines(h.buf, h.id, first, stop, original, notes)
  register({
    kind = "lines",
    buf = h.buf,
    id = h.id,
    original = original,
    seq = seq,
    notes = notes,
    label = marks.label,
    word_marks = marks.word_marks
  })
end

---@param h     agent.gen.WritingHunk
---@param first integer
---@param stop  integer
local function settle_lines(h, first, stop)
  put_lines(h, first, stop, h.original, seq_of(h), h.notes)
end

--- Pending hunks touching it join it, as nothing would tell which side of
--- them its lines went back to.
---@param h   agent.gen.WritingHunk
---@param gap integer
local function settle_deletion(h, gap)
  local placed = vim.tbl_filter(function (t)
    return t.hunk ~= h and is_pending(t.hunk) and touches(t, gap, gap)
  end, sorted(h.buf))
  table.insert(placed, { hunk = h, first = gap, stop = gap, top = gap, bottom = gap })
  table.sort(placed, before)
  local c = merge(h.buf, placed, gap, gap)
  for _, n in ipairs(c.taken) do
    if n ~= h then unregister(n) end
  end
  local seq = earliest(c.seq, seq_of(h))
  if c.from < c.to then
    put_lines(h, c.from, c.to, c.original, seq, c.notes)
  else
    put_deletion(h.buf, c.from, c.original, seq, c.notes, h.id)
  end
end

---@param h agent.gen.WritingHunk
function M.settle(h)
  if not registered(h) then return end
  settle_lines(h, line_span(h))
end

--- For a block that wrote nothing: `remove` deletes the empty row it was
--- given, and the hunk keeps only what it took in besides. The buffer's
--- only row can't go, so it stays as an empty line.
---@param h      agent.gen.WritingHunk
---@param remove fun()
function M.settle_removed(h, remove)
  if not registered(h) then
    remove()
    return
  end
  local first, stop = line_span(h)
  if vim.api.nvim_buf_line_count(h.buf) == 1 then
    settle_lines(h, first, stop)
    return
  end
  remove()
  stop = stop - 1
  if first < stop then settle_lines(h, first, stop) else settle_deletion(h, first) end
end

---@return integer[] loaded buffers holding hunks
local function held()
  local out = {}
  for buf in pairs(bufs) do
    if vim.api.nvim_buf_is_loaded(buf) then table.insert(out, buf) end
  end
  table.sort(out)
  return out
end

---@param buf integer
---@return agent.gen.PendingPlaced[] by position
function M.pending(buf)
  return vim.tbl_filter(function (t) return is_pending(t.hunk) end, sorted(buf))
end

---@return agent.gen.PendingPlaced[] every pending hunk in loaded buffers, by buffer then position
function M.all()
  local out = {}
  for _, buf in ipairs(held()) do vim.list_extend(out, M.pending(buf)) end
  return out
end

--- A picker holds hunks across refreshes, so one resolved meanwhile (or
--- merged away) is ignored rather than acted on twice.
---@param h agent.gen.Hunk
---@return TypeGuard<agent.gen.PendingHunk>
local function live(h)
  return h.kind ~= "writing" and registered(h)
end

---@param h agent.gen.Hunk
function M.accept_hunk(h)
  if not live(h) then return end
  unregister(h)
  resolved(h.buf)
end

---@param h agent.gen.Hunk
function M.decline_hunk(h)
  if not live(h) then return end
  decline(h)
  resolved(h.buf)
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

---@param buf integer
---@return integer writing
local function accept_buf(buf)
  return each_pending(buf, unregister)
end

--- One undo step brings their text back, though not as pending hunks.
---@param buf integer
---@return integer writing
local function decline_buf(buf)
  local declined, writing = 0, 0
  vim.api.nvim_buf_call(buf, function ()
    writing = each_pending(buf, function (h)
      if declined > 0 then pcall(vim.cmd.undojoin) end
      declined = declined + 1
      decline(h)
    end)
  end)
  return writing
end

---@param resolve fun(buf: integer): integer
local function resolve_everywhere(resolve)
  local buffers = held()
  if #buffers == 0 then
    notify.info(NOTHING_PENDING)
    return
  end
  local writing = 0
  for _, buf in ipairs(buffers) do
    writing = writing + resolve(buf)
    resolved(buf)
  end
  report_writing(writing)
end

--- Every pending hunk in every loaded buffer, saving each buffer left with none.
function M.accept_all()
  resolve_everywhere(accept_buf)
end

function M.decline_all()
  resolve_everywhere(decline_buf)
end

---@param buf integer
---@return agent.gen.PendingPlaced? the pending hunk under the cursor, quietly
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
