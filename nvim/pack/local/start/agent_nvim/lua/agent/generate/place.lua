local follow = require("agent.generate.follow")
local hunks = require("agent.generate.hunks")
local seen = require("agent.generate.seen")
local target = require("agent.generate.target")
local util = require("agent.generate.util")

--- Where blocks go, and writing them there.
---@class AgentGeneratePlace
local M = {}

--- What placing blocks takes of a run.
---@class agent.gen.Placing
---@field ns      integer
---@field buf     integer
---@field cwd     string
---@field target  agent.gen.InsertTarget | agent.gen.AboveTarget | agent.gen.GapTarget | agent.gen.ReplaceTarget
---@field bufs    table<integer, agent.gen.BufState>
---@field regions agent.gen.Region[] written blocks, in order
---@field read    table<string, string?> the bytes of each file Claude read, by `seen.key`

---@class agent.gen.BufState
---@field buf      integer
---@field before   agent.gen.Before
---@field tick?    integer changedtick after our last edit: an edit made when it still matches joins our undo step
---@field seq?     integer undo sequence after our last edit, for when a write moved the tick
---@field follow   agent.gen.Follow where the lines Claude saw are, by 1-based number
---@field apart?   agent.gen.Apart for another file, which follows only the lines it has as Claude read them
---@field replaced table<integer, agent.gen.Region?> the block that took each line, numbered as Claude saw it
---@field cursor?  agent.gen.CursorLine nil without a cursor on a line of code or a blank one

--- Kept as Claude was told, since the target becomes a gap once its line is
--- taken out.
---@class agent.gen.CursorLine
---@field line  integer numbered as Claude saw it
---@field above boolean whether code goes above the line instead of into it

--- What a buffer held when this reply first touched it. `absent`: no file
--- on disk and an empty buffer, so a block written there creates the file.
--- `made`: absent, in a buffer this reply made for it.
---@alias agent.gen.Before "made" | "absent" | "present"

--- The lines, as Claude saw them, a block replaces. A block that takes
--- lines and writes nothing deletes them.
---@alias agent.gen.Takes agent.gen.TakesNothing | agent.gen.TakesLines | agent.gen.TakesSelection

---@class agent.gen.TakesNothing
---@field kind "nothing"

---@class agent.gen.TakesLines
---@field kind  "lines"
---@field first integer
---@field last  integer

---@class agent.gen.TakesSelection
---@field kind  "selection"
---@field lines integer[]

--- A block being written.
---@class agent.gen.Region
---@field buf   integer
---@field start integer extmark id, left gravity
---@field stop  integer extmark id, right gravity: where the next text goes
---@field dest  agent.gen.Dest where it landed: `replace lines` over the selection as `here`
---@field takes agent.gen.TakesNothing | agent.gen.TakesLines | agent.gen.TakesSelection
---@field text  string what reached the buffer
---@field note? string why, from its header

--- How a block gets a place to write.
---@alias agent.gen.Room agent.gen.InlineRoom | agent.gen.LinesRoom | agent.gen.SplitRoom

--- Writes into row `row` as it is.
---@class agent.gen.InlineRoom
---@field kind "inline"
---@field row  integer
---@field col  integer

--- `apply` replaces `count` rows from `first` (none: it inserts before
--- `first`) with one empty row to write in.
---@class agent.gen.LinesRoom
---@field kind  "lines"
---@field first integer
---@field count integer
---@field apply fun()

--- Breaks row `row` at `col`, the end of the previous block written here,
--- which mark `after` moves back to, and writes on the new row below.
---@class agent.gen.SplitRoom
---@field kind  "split"
---@field row   integer
---@field col   integer
---@field after integer

---@class agent.gen.Placement
---@field room   agent.gen.InlineRoom | agent.gen.LinesRoom | agent.gen.SplitRoom
---@field landed agent.gen.Dest
---@field takes  agent.gen.Takes

---@param buf integer
---@return agent.gen.Before
local function found_as(buf)
  if util.is_empty(buf) and not vim.uv.fs_stat(vim.api.nvim_buf_get_name(buf)) then return "absent" end
  return "present"
end

--- Follows the rows Claude's lines are at so `after line N` still finds line
--- N after earlier blocks have shifted the buffer.
---@param job    agent.gen.Placing
---@param buf    integer
---@param rows   table<integer, integer> 0-based, by line number as Claude saw it
---@param before agent.gen.Before
---@param apart? agent.gen.Apart
---@return agent.gen.BufState
local function track_as(job, buf, rows, before, apart)
  ---@type agent.gen.BufState
  local st = { buf = buf, before = before, follow = follow.start(buf, job.ns, rows), apart = apart, replaced = {} }
  job.bufs[buf] = st
  return st
end

--- Call before reading where anything of the run is. The line a cursor was on
--- may have been taken out, which leaves a gap.
---@param job agent.gen.Placing
function M.look(job)
  for _, st in pairs(job.bufs) do st.follow:look() end
  local t, own = job.target, job.bufs[job.buf]
  if (t.kind == "insert" or t.kind == "above") and own and own.follow:lost(t.at) then
    job.target = target.gap(job.buf, job.ns, (util.pos(job.buf, job.ns, t.at)))
  end
end

---@param job agent.gen.Placing
function M.release(job)
  for _, st in pairs(job.bufs) do st.follow:stop() end
end

---@param from integer 0-based
---@param to   integer 0-based, inclusive
---@return table<integer, integer> rows of the lines when Claude saw the buffer as it is
local function same_rows(from, to)
  local rows = {}
  for row = from, to do rows[row + 1] = row end
  return rows
end

--- Before any block, with the rows Claude is sent of the run's own buffer.
---@param job  agent.gen.Placing
---@param from integer 0-based
---@param to   integer 0-based, inclusive
---@param at   agent.gen.InsertAnchor | agent.gen.GapAnchor | agent.gen.ReplaceAnchor where its target is
function M.track(job, from, to, at)
  local st = track_as(job, job.buf, same_rows(from, to), found_as(job.buf))
  local kind = job.target.kind
  if kind == "insert" or kind == "above" then st.cursor = { line = target.rows(at) + 1, above = kind == "above" } end
end

--- A write bumps changedtick without an edit, so a moved tick falls back to
--- the undo sequence, which only an edit or an undo changes. Called from
--- within the buffer, as changenr() reads the current one.
---@param st agent.gen.BufState
---@return boolean
local function joinable(st)
  if st.tick == nil then return false end
  if st.tick == vim.api.nvim_buf_get_changedtick(st.buf) then return true end
  return st.seq == vim.fn.changenr()
end

---@param st agent.gen.BufState
---@param fn fun()
local function edit(st, fn)
  vim.api.nvim_buf_call(st.buf, function ()
    if joinable(st) then pcall(vim.cmd.undojoin) end
    fn()
    st.tick = vim.api.nvim_buf_get_changedtick(st.buf)
    st.seq = vim.fn.changenr()
  end)
end

--- The real path of `p`, or of its deepest existing ancestor with the rest
--- appended, so a symlink anywhere on the way is followed before containment
--- is checked. Nil when a component exists but can't be resolved, such as a
--- dangling symlink, whose target a write would create wherever it points.
---@param p string
---@return string?
local function realpath(p)
  local rest = {}
  local dir = p
  while not vim.uv.fs_realpath(dir) do
    if vim.uv.fs_lstat(dir) then return nil end
    local parent = vim.fs.dirname(dir)
    if parent == dir then return p end
    table.insert(rest, 1, vim.fs.basename(dir))
    dir = parent
  end
  return vim.fs.joinpath(vim.uv.fs_realpath(dir) --[[@as string]], unpack(rest))
end

---@param root string
---@param p    string
---@return string? err
local function refuse(root, p)
  if not vim.fs.relpath(root, p) then return "is outside the project" end
end

---@param cwd string
---@param p   string absolute
---@return string? err
local function check(cwd, p)
  local real = realpath(p)
  if not real then return "goes through a link that can't be followed" end
  return refuse(cwd, p) or refuse(vim.uv.fs_realpath(cwd) or cwd, real)
end

--- Claude copying a header form or an example literally, rather than
--- naming a file.
---@param path string
---@return boolean
local function placeholder(path)
  local lower = path:lower()
  return vim.fs.basename(lower) == "path" or path:find("[<>]") ~= nil or vim.startswith(lower, "path/to/")
end

---@param job  agent.gen.Placing
---@param path string
---@return string? abs, string? err
local function resolve(job, path)
  if placeholder(path) then return nil, path .. " is a placeholder, not a file path" end
  local p = vim.fs.normalize(path)
  if p:sub(1, 1) ~= "/" then p = vim.fs.normalize(vim.fs.joinpath(job.cwd, p)) end
  local err = check(job.cwd, p)
  if err then return nil, path .. " " .. err end
  return p
end

--- The path was checked when the block landed, but a link created before the
--- user saves would still redirect the write, so it is checked again then.
---@param buf integer
---@param cwd string
---@param abs string
local function guard_writes(buf, cwd, abs)
  vim.api.nvim_create_autocmd("BufWritePre", {
    group = vim.api.nvim_create_augroup("agent_generate_guard_" .. buf, { clear = true }),
    buffer = buf,
    callback = function ()
      local err = check(cwd, abs)
      if err then error(("agent: not writing %s: it now %s"):format(abs, err), 0) end
    end
  })
end

---@param abs string
---@param cwd string
---@return integer buf
local function load_file(abs, cwd)
  local buf = vim.fn.bufadd(abs)
  vim.fn.bufload(buf)
  vim.bo[buf].buflisted = true
  guard_writes(buf, cwd, abs)
  if vim.uv.fs_stat(abs) then return buf end
  if vim.bo[buf].filetype == "" then
    local ft = vim.filetype.match({ buf = buf, filename = abs })
    if ft then vim.bo[buf].filetype = ft end
  end
  vim.api.nvim_create_autocmd("BufWritePre", {
    buffer = buf,
    once = true,
    callback = function () vim.fn.mkdir(vim.fs.dirname(abs), "p") end
  })
  return buf
end

--- Buffer numbers only grow, so one above `newest` is new.
---@param buf    integer
---@param newest integer the highest buffer number before `buf` was loaded
---@return agent.gen.Before
local function loaded_as(buf, newest)
  local found = found_as(buf)
  return found == "absent" and buf > newest and "made" or found
end

--- Hunks written into an older version of the file could only be saved over
--- the newer one. An undo of the first of them leaves the newer version there.
---@param buf integer
local function catch_up(buf)
  hunks.reload_changed(buf)
  vim.api.nvim_buf_call(buf, function () vim.cmd("let &l:undolevels = &l:undolevels") end)
end

--- Claude is about to read the file at `path`, whose line numbers its blocks
--- then go by, whatever happens to the file before they land.
---@param job  agent.gen.Placing
---@param path string
function M.reads(job, path)
  local abs = resolve(job, path)
  if not abs then return end
  local key = seen.key(abs)
  job.read[key] = seen.snapshot(abs)
end

---@param buf  integer
---@param read string? what Claude read
---@param disk string? the file now
---@return agent.gen.ApartWhy
local function why_apart(buf, read, disk)
  if vim.bo[buf].modified then return #hunks.pending(buf) > 0 and "pending" or "unsaved" end
  return read == disk and "stale" or "changed"
end

--- A file it didn't read, such as one it only searched, is taken as it is now.
---@param job    agent.gen.Placing
---@param buf    integer
---@param abs    string
---@param before agent.gen.Before
---@return agent.gen.BufState
local function track_file(job, buf, abs, before)
  if before ~= "present" then return track_as(job, buf, same_rows(0, 0), before) end
  catch_up(buf)
  local disk = seen.snapshot(abs)
  local read = job.read[seen.key(abs)] or disk
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local apart = seen.map(read, vim.bo[buf].fileencoding, lines, why_apart(buf, read, disk))
  return track_as(job, buf, apart.rows, before, apart)
end

---@param job agent.gen.Placing
---@param abs string
---@return agent.gen.BufState
local function file_state(job, abs)
  local newest = vim.fn.bufnr("$")
  local buf = load_file(abs, job.cwd)
  return job.bufs[buf] or track_file(job, buf, abs, loaded_as(buf, newest))
end

---@type table<agent.gen.ApartWhy, string>
local LOST = {
  unsaved = "%s has unsaved changes there, so those lines aren't the ones claude read. Save it and ask again",
  pending = "%s has pending changes from an earlier reply, so those lines aren't the ones claude read. Accept or decline them and ask again",
  changed = "%s changed on disk there after claude read it. Ask again",
  stale = "the buffer of %s is out of date there. Reload it with :edit and ask again"
}

---@param job agent.gen.Placing
---@param buf integer
---@param abs string
---@return string? why a `new file` block can't have it
local function taken(job, buf, abs)
  local stat = vim.uv.fs_stat(abs)
  if stat and stat.size > 0 then return "already exists, so nothing was added to it" end
  for _, r in ipairs(job.regions) do
    if r.buf == buf then return "was already written by this reply" end
  end
  if util.is_empty(buf) then return nil end
  if #hunks.pending(buf) > 0 then return "is still pending from an earlier reply. Accept or decline it first" end
  return "is already open with text in it, so nothing was added to it"
end

---@param job  agent.gen.Placing
---@param dest agent.gen.Dest
---@return agent.gen.BufState? st, agent.gen.Dest? landed, string? err
local function resolve_dest(job, dest)
  local path = dest.path
  if not path then return job.bufs[job.buf], dest end
  local abs, err = resolve(job, path)
  if not abs then return nil, nil, err end
  local st = file_state(job, abs)
  local apart = st.apart
  if apart and seen.lost(apart, dest) then return nil, nil, LOST[apart.why]:format(path) end
  if dest.kind ~= "new" then return st, dest end
  local why = taken(job, st.buf, abs)
  if why then return nil, nil, path .. " " .. why end
  return st, dest
end

---@param job agent.gen.Placing
---@return agent.gen.Region[] blocks written at the cursor or selection, in order
function M.here_regions(job)
  return vim.tbl_filter(function (r) return r.dest.kind == "here" end, job.regions)
end

---@param job agent.gen.Placing
---@return agent.gen.Region?
local function last_here(job)
  local here = M.here_regions(job)
  return here[#here]
end

---@param region agent.gen.Region
---@return boolean whether it took lines and wrote no code, leaving nothing in their place
local function deletes(region)
  return region.takes.kind ~= "nothing" and region.text == ""
end

---@param job    agent.gen.Placing
---@param region agent.gen.Region
---@return boolean whether nothing of it is left, as it deleted its lines or the user deleted what it wrote
local function is_gone(job, region)
  if region.text == "" then return deletes(region) end
  return vim.deep_equal({ util.pos(region.buf, job.ns, region.start) }, { util.pos(region.buf, job.ns, region.stop) })
end

---@param job agent.gen.Placing
---@param buf integer
---@param row integer
---@return integer row the row itself, or the last row of the block written over it
local function past_regions(job, buf, row)
  for _, r in ipairs(job.regions) do
    if r.buf == buf and not is_gone(job, r) then
      local first, last = util.pos(buf, job.ns, r.start), util.pos(buf, job.ns, r.stop)
      if row >= first and row <= last then return last end
    end
  end
  return row
end

--- Code asked for above a line that a block starts by replacing goes above that
--- block.
---@param st agent.gen.BufState
---@return agent.gen.Region? the block
local function below_cursor(st)
  local cursor = st.cursor
  if not (cursor and cursor.above) then return nil end
  local taker = st.replaced[cursor.line]
  if taker and taker.takes.kind == "lines" and taker.takes.first == cursor.line then return taker end
end

---@param st   agent.gen.BufState
---@param dest agent.gen.Dest
---@return integer? line the one a block goes after, which the cursor's is once a block took it
local function after_line(st, dest)
  if dest.kind == "after" or dest.kind == "after_in" then return dest.line end
  local cursor = st.cursor
  if dest.kind == "here" and cursor and st.replaced[cursor.line] and not below_cursor(st) then return cursor.line end
end

--- Lines one block took have only it to go after, so what went after an
--- earlier one of them counts too.
---@param job  agent.gen.Placing
---@param st   agent.gen.BufState
---@param line integer
---@return agent.gen.Region? the block a new one after the line goes below
local function last_after(job, st, line)
  local taker = st.replaced[line]
  local last, at = nil, 0 ---@type agent.gen.Region?, integer
  for _, r in ipairs(job.regions) do
    local l = r.buf == st.buf and after_line(st, r.dest)
    if l and at <= l and l <= line and (l == line or taker and st.replaced[l] == taker) then last, at = r, l end
  end
  return last
end

--- A region with nothing left has its start where its lines were.
---@param job    agent.gen.Placing
---@param region agent.gen.Region
---@return integer row a line after the region goes at
local function row_past(job, region)
  if is_gone(job, region) then return (util.pos(region.buf, job.ns, region.start)) end
  return past_regions(job, region.buf, (util.text_pos(region.buf, job.ns, region.stop))) + 1
end

---@param job  agent.gen.Placing
---@param st   agent.gen.BufState
---@param line integer
---@return integer? row the new line goes at
---@return string? err
local function row_after(job, st, line)
  local prev = last_after(job, st, line)
  if prev then return row_past(job, prev) end
  if line <= 0 then return 0 end
  local taker = st.replaced[line]
  if taker then
    local first = taker.takes.kind == "selection" or deletes(taker) and taker == below_cursor(st)
    return row_past(job, first and last_here(job) or taker)
  end
  local stop = st.follow:look().stop[line]
  if not stop then return nil, ("line %d isn't in %s"):format(line, vim.fs.basename(util.buf_name(st.buf))) end
  return stop > 0 and past_regions(job, st.buf, stop - 1) + 1 or 0
end

--- set_text rather than set_lines: it leaves the replaced lines' marks at
--- the replacement, so `after line N` inside them lands after it.
---@param buf   integer
---@param first integer
---@param last  integer inclusive
---@return agent.gen.Room
local function replace_room(buf, first, last)
  return {
    kind = "lines",
    first = first,
    count = last - first + 1,
    apply = function ()
      vim.api.nvim_buf_set_text(buf, first, 0, last, #util.line(buf, last), { "" })
    end
  }
end

--- The empty row of a buffer with no lines is written over.
---@param buf integer
---@param row integer new lines go before it, at the end when it is past that
---@return agent.gen.Room
local function gap_room(buf, row)
  if util.has_no_lines(buf) then return { kind = "inline", row = 0, col = 0 } end
  row = math.min(row, vim.api.nvim_buf_line_count(buf))
  return {
    kind = "lines",
    first = row,
    count = 0,
    apply = function () vim.api.nvim_buf_set_lines(buf, row, row, false, { "" }) end
  }
end

--- A blank row the cursor is on is written over rather than into.
---@param buf integer
---@param row integer
---@param col integer
---@return agent.gen.Room
local function cursor_room(buf, row, col)
  if util.line(buf, row):match("^%s+$") then return replace_room(buf, row, row) end
  return { kind = "inline", row = row, col = col }
end

---@param job   agent.gen.Placing
---@param buf   integer
---@param first integer
---@param last  integer inclusive
---@return agent.gen.Region? the first written block on those rows
local function written_on(job, buf, first, last)
  for _, r in ipairs(job.regions) do
    if r.buf == buf and not is_gone(job, r)
      and first <= util.pos(buf, job.ns, r.stop) and util.pos(buf, job.ns, r.start) <= last then
      return r
    end
  end
end

---@param st   agent.gen.BufState
---@param from integer
---@param to   integer inclusive
---@return agent.gen.Region? the block on the selection when it took any of them
local function taken_by(st, from, to)
  local found
  for line, taker in pairs(st.replaced) do
    if from <= line and line <= to then
      if taker.takes.kind == "selection" then return taker end
      found = taker
    end
  end
  return found
end

---@param job   agent.gen.Placing
---@param block agent.gen.Region? nil when lines moved
---@return string why lines overlapping it are refused
local function conflict(job, block)
  if target.here_label(job.target) ~= "selection" then return "overlap code this reply already wrote" end
  if block and block.dest.kind == "here" then return "overlap the selection, which an earlier block already replaced" end
  return "overlap code this reply already wrote outside the selection"
end

---@param st    agent.gen.BufState
---@param first integer
---@param last  integer inclusive
---@return integer[] line numbers as Claude saw them, not yet taken, that are in rows `first`..`last`
local function untaken_in(st, first, last)
  local out = {}
  for line, row in pairs(st.follow:look().first) do
    if not st.replaced[line] and row >= first and row <= last then table.insert(out, line) end
  end
  return out
end

--- The selection's rows, until a block has replaced them.
---@param job agent.gen.Placing
---@param buf integer
---@return { first: integer, last: integer }?
local function open_selection(job, buf)
  if buf ~= job.buf or #M.here_regions(job) > 0 then return nil end
  local a = target.anchor(buf, job.ns, job.target)
  if a.kind ~= "replace" then return nil end
  return { first = a.first, last = a.last }
end

---@type agent.gen.Takes
local NOTHING = { kind = "nothing" }
---@type agent.gen.Dest
local HERE = { kind = "here" }

--- Rows `first`..`last` hold the selection, and may reach past it.
---@param job   agent.gen.Placing
---@param st    agent.gen.BufState
---@param first integer
---@param last  integer inclusive
---@param label string what the block names, for errors
---@return agent.gen.Placement? placement, string? err
local function replace_selection(job, st, first, last, label)
  local written = written_on(job, st.buf, first, last)
  if written then return nil, ("%s %s"):format(label, conflict(job, written)) end
  return {
    room = replace_room(st.buf, first, last),
    landed = HERE,
    takes = { kind = "selection", lines = untaken_in(st, first, last) }
  }
end

--- A block after one with nothing left goes where that was.
---@param job  agent.gen.Placing
---@param prev agent.gen.Region
---@return agent.gen.Room
local function after_here(job, prev)
  local buf = job.buf
  if is_gone(job, prev) then return gap_room(buf, row_past(job, prev)) end
  local r, c = util.text_pos(buf, job.ns, prev.stop)
  return { kind = "split", row = r, col = c, after = prev.stop }
end

---@param job agent.gen.Placing
---@param st  agent.gen.BufState
---@return agent.gen.Placement? placement, string? err
local function place_here(job, st)
  local buf = job.buf
  local prev = last_here(job)
  if prev then return { room = after_here(job, prev), landed = HERE, takes = NOTHING } end
  local replaced = below_cursor(st)
  if replaced then return { room = gap_room(buf, (util.pos(buf, job.ns, replaced.start))), landed = HERE, takes = NOTHING } end
  local below = after_line(st, HERE)
  if below then
    local row, err = row_after(job, st, below)
    if not row then return nil, err end
    return { room = gap_room(buf, row), landed = HERE, takes = NOTHING }
  end
  local a = target.anchor(buf, job.ns, job.target)
  if a.kind == "replace" then return replace_selection(job, st, a.first, a.last, "the selection's lines") end
  local room = a.kind == "gap" and gap_room(buf, a.before) or cursor_room(buf, a.row, a.col)
  return { room = room, landed = HERE, takes = NOTHING }
end

---@param st    agent.gen.BufState
---@param at    agent.gen.Lines
---@param from  integer
---@param to    integer inclusive
---@param first integer their first row
---@param stop  integer exclusive
---@return boolean whether another line Claude saw is on those rows too, joined to them or moved there
local function mixed(st, at, from, to, first, stop)
  return vim.iter(pairs(at.first)):any(function (line, row)
    return (line < from or line > to) and not st.replaced[line] and row < stop and first < at.stop[line]
  end)
end

--- A range over the selection replaces it, together with the range's lines
--- outside it, as `@@ selection` would.
---@param job    agent.gen.Placing
---@param st     agent.gen.BufState
---@param landed agent.gen.Dest
---@param from   integer 1-based line number as Claude saw it
---@param to     integer inclusive
---@return agent.gen.Placement? placement, string? err
local function replace_lines(job, st, landed, from, to)
  local lines = ("lines %d-%d"):format(from, to)
  if from > to then return nil, lines .. " are backwards" end
  local taker = taken_by(st, from, to)
  if taker then return nil, ("%s %s"):format(lines, conflict(job, taker)) end
  local at, name = st.follow:look(), vim.fs.basename(util.buf_name(st.buf))
  local first, stop = at.first[from], at.stop[to]
  if not (first and stop) then return nil, ("%s aren't all in %s"):format(lines, name) end
  if at.first[to] < first then return nil, ("%s %s"):format(lines, conflict(job)) end
  if mixed(st, at, from, to, first, stop) then return nil, ("%s are mixed with others in %s now"):format(lines, name) end
  local last = stop - 1
  local sel = open_selection(job, st.buf)
  if sel and first <= sel.last and sel.first <= last then
    return replace_selection(job, st, math.min(first, sel.first), math.max(last, sel.last), lines)
  end
  local written = written_on(job, st.buf, first, last)
  if written then return nil, ("%s %s"):format(lines, conflict(job, written)) end
  local room = first < stop and replace_room(st.buf, first, last) or gap_room(st.buf, first)
  return { room = room, landed = landed, takes = { kind = "lines", first = from, last = to } }
end

---@param job    agent.gen.Placing
---@param st     agent.gen.BufState
---@param landed agent.gen.HereDest | agent.gen.AfterDest | agent.gen.AfterInDest | agent.gen.AppendDest | agent.gen.NewDest | agent.gen.ReplaceDest | agent.gen.ReplaceInDest
---@return agent.gen.Placement? placement, string? err
local function make_room(job, st, landed)
  if landed.kind == "here" then return place_here(job, st) end
  if landed.kind == "new" then return { room = { kind = "inline", row = 0, col = 0 }, landed = landed, takes = NOTHING } end
  if landed.kind == "replace" or landed.kind == "replace_in" then
    return replace_lines(job, st, landed, landed.first, landed.last)
  end
  local row, err
  if landed.kind == "after" or landed.kind == "after_in" then
    row, err = row_after(job, st, landed.line)
    if not row then return nil, err end
  else
    row = vim.api.nvim_buf_line_count(st.buf)
  end
  return { room = gap_room(st.buf, row), landed = landed, takes = NOTHING }
end

---@param st     agent.gen.BufState
---@param landed agent.gen.Dest
---@return agent.gen.Provenance
local function provenance(st, landed)
  if landed.kind == "new" and st.before == "made" then return "created" end
  return "found"
end

--- The split row joins the hunk of the block before it.
---@param job       agent.gen.Placing
---@param st        agent.gen.BufState
---@param placement agent.gen.Placement
---@param note?     string
---@return agent.gen.Hunk? hunk, string? err
local function open_room(job, st, placement, note)
  local buf, room = st.buf, placement.room
  local made = provenance(st, placement.landed)
  if room.kind == "inline" then return hunks.open(buf, room.row, 1, made, note) end
  if room.kind == "split" then
    return hunks.change(buf, room.row, 1, made, note, function ()
      edit(st, function ()
        vim.api.nvim_buf_set_text(buf, room.row, room.col, room.row, room.col, { "", "" })
        vim.api.nvim_buf_set_extmark(buf, job.ns, room.row, room.col, { id = room.after, right_gravity = true })
      end)
    end)
  end
  return hunks.change(buf, room.first, room.count, made, note, function () edit(st, room.apply) end)
end

---@param room agent.gen.InlineRoom | agent.gen.LinesRoom | agent.gen.SplitRoom
---@return integer row, integer col where the block's text goes once its room is open
local function writes_at(room)
  if room.kind == "inline" then return room.row, room.col end
  if room.kind == "split" then return room.row + 1, 0 end
  return room.first, 0
end

---@param st     agent.gen.BufState
---@param region agent.gen.Region
local function claim_lines(st, region)
  local takes = region.takes
  if takes.kind == "lines" then
    for line = takes.first, takes.last do st.replaced[line] = region end
  elseif takes.kind == "selection" then
    for _, line in ipairs(takes.lines) do st.replaced[line] = region end
  end
end

--- A block that ended before its first word leaves its lines to later ones.
---@param st     agent.gen.BufState
---@param region agent.gen.Region
local function give_back_lines(st, region)
  region.takes = NOTHING
  for line, taker in pairs(st.replaced) do
    if taker == region then st.replaced[line] = nil end
  end
end

--- A new mark, as giving the old one another gravity where it is breaks
--- Neovim's order of the marks there.
---@param job    agent.gen.Placing
---@param region agent.gen.Region
---@param row    integer
---@param col    integer
---@param right  boolean its gravity: whether lines put in right above the block push it down
local function move_start(job, region, row, col, right)
  vim.api.nvim_buf_del_extmark(region.buf, job.ns, region.start)
  region.start = vim.api.nvim_buf_set_extmark(region.buf, job.ns, row, col, { right_gravity = right, strict = false })
end

--- Lines deleted from right below `line` go below what is written after it.
---@param job  agent.gen.Placing
---@param st   agent.gen.BufState
---@param line integer as Claude saw it
---@param row  integer where that is written
local function push_deleted(job, st, line, row)
  for l, taker in pairs(st.replaced) do
    if l > line and taker ~= st.replaced[line] and deletes(taker) and util.pos(st.buf, job.ns, taker.start) == row then
      move_start(job, taker, row + 1, 0, false)
    end
  end
end

---@param job   agent.gen.Placing
---@param dest  agent.gen.Dest
---@param note? string
---@return agent.gen.Region? region, agent.gen.Hunk? hunk, string? err
function M.open_block(job, dest, note)
  M.look(job)
  local st, landed, err = resolve_dest(job, dest)
  if not (st and landed) then return nil, nil, err end
  local placement
  placement, err = make_room(job, st, landed)
  if not placement then return nil, nil, err end
  local hunk
  hunk, err = open_room(job, st, placement, note)
  if not hunk then return nil, nil, err end
  local buf = st.buf
  local row, col = writes_at(placement.room)
  local line = after_line(st, placement.landed)
  if line then push_deleted(job, st, line, row) end
  ---@type agent.gen.Region
  local region = {
    buf = buf,
    start = vim.api.nvim_buf_set_extmark(buf, job.ns, row, col, { right_gravity = false }),
    stop = vim.api.nvim_buf_set_extmark(buf, job.ns, row, col, { right_gravity = true }),
    dest = placement.landed,
    takes = placement.takes,
    text = "",
    note = note
  }
  claim_lines(st, region)
  return region, hunk
end

---@param job    agent.gen.Placing
---@param region agent.gen.Region
---@param hunk   agent.gen.Hunk
---@param text   string
---@return integer? row where the text now ends, nil when the hunk no longer has the row it goes on
function M.insert(job, region, hunk, text)
  local buf = region.buf
  local st = job.bufs[buf]
  M.look(job)
  local r, c = util.mark(buf, job.ns, region.stop)
  if not (r and c and hunks.has_row(hunk, r)) or st.follow:lost(region.stop) then
    if region.text == "" then give_back_lines(st, region) end
    return nil
  end
  region.text = region.text .. text
  edit(st, function ()
    vim.api.nvim_buf_set_text(buf, r, c, r, c, vim.split(text, "\n", { plain = true }))
  end)
  hunks.wrote(hunk)
  return (util.pos(buf, job.ns, region.stop))
end

--- A block that took lines and wrote nothing deletes them, so the empty
--- row left for it goes too.
---@param job    agent.gen.Placing
---@param region agent.gen.Region
---@param hunk   agent.gen.Hunk
local function settle(job, region, hunk)
  local buf = region.buf
  if not deletes(region) then
    hunks.settle(hunk)
    return
  end
  hunks.settle_removed(hunk, function ()
    local row = util.pos(buf, job.ns, region.start)
    if not hunks.has_row(hunk, row) or util.line(buf, row) ~= "" then return end
    edit(job.bufs[buf], function () vim.api.nvim_buf_set_lines(buf, row, row + 1, false, {}) end)
  end)
end

--- A block written right above the selection isn't part of it.
---@param job    agent.gen.Placing
---@param region agent.gen.Region
local function keep_out_of_selection(job, region)
  local t, st = job.target, job.bufs[region.buf]
  local sel = open_selection(job, region.buf)
  if t.kind ~= "replace" or not (sel and st and after_line(st, region.dest)) then return end
  if util.pos(region.buf, job.ns, region.start) ~= sel.first then return end
  target.start_at(region.buf, job.ns, t, row_past(job, region))
end

---@param job    agent.gen.Placing
---@param region agent.gen.Region
---@param hunk   agent.gen.Hunk
function M.close(job, region, hunk)
  local buf = region.buf
  table.insert(job.regions, region)
  if not vim.api.nvim_buf_is_loaded(buf) then return end
  M.look(job)
  settle(job, region, hunk)
  if deletes(region) then return end
  local row, col = util.pos(buf, job.ns, region.start)
  move_start(job, region, row, col, true)
  keep_out_of_selection(job, region)
end

return M
