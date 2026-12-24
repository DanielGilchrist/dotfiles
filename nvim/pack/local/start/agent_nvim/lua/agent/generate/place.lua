local hunks = require("agent.generate.hunks")
local target = require("agent.generate.target")
local util = require("agent.generate.util")

--- Where blocks go, and writing them there.
---@class AgentGeneratePlace
local M = {}

---@class agent.gen.BufState
---@field buf      integer
---@field before   agent.gen.Before
---@field tick?    integer changedtick after our last edit: an edit made when it still matches joins our undo step
---@field seq?     integer undo sequence after our last edit, for when a write moved the tick
---@field lines    table<integer, integer> 1-based line number as Claude saw it -> extmark id over it, invalid once all of it is deleted
---@field replaced table<integer, agent.gen.Taker?> line numbers as Claude saw them that a block took: their marks now sit on the lines after them

--- What a buffer held when this reply first touched it. `absent`: no file
--- on disk and an empty buffer, so a block written there creates the file.
--- `made`: absent, in a buffer this reply made for it. `modified`: another
--- file with unsaved changes, so its lines aren't those Claude read on disk.
---@alias agent.gen.Before "made" | "absent" | "present" | "modified"

--- What took a line: a `replace lines` block of its own, or the selection,
--- which holds whatever the blocks written there left.
---@class agent.gen.Taker
---@field kind   "lines" | "selection"
---@field region agent.gen.Region the block that took it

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
---@field dest  agent.gen.Dest where it landed: `new` on a file with content lands as `append`, `replace lines` over the selection as `here`
---@field takes agent.gen.TakesNothing | agent.gen.TakesLines | agent.gen.TakesSelection
---@field text  string what reached the buffer
---@field note? string why, from its header

--- A written block. `deleted`: a block that took lines and wrote no code,
--- leaving nothing in their place.
---@class agent.gen.Block : agent.gen.Region
---@field outcome "wrote" | "deleted"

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

---@param job    agent.gen.Job
---@param buf    integer
---@param from   integer
---@param to     integer
---@param before agent.gen.Before
---@return agent.gen.BufState
local function track_as(job, buf, from, to, before)
  ---@type agent.gen.BufState
  local st = { buf = buf, before = before, lines = {}, replaced = {} }
  for row = from, to do
    st.lines[row + 1] = vim.api.nvim_buf_set_extmark(buf, job.ns, row, 0, { end_row = row + 1, end_col = 0, invalidate = true, strict = false })
  end
  job.bufs[buf] = st
  return st
end

--- Marks rows `from`..`to` so `after line N` still finds line N after
--- earlier blocks have shifted the buffer.
---@param job  agent.gen.Job
---@param buf  integer
---@param from integer 0-based
---@param to   integer 0-based, inclusive
---@return agent.gen.BufState
function M.track(job, buf, from, to)
  return track_as(job, buf, from, to, found_as(buf))
end

---@param job agent.gen.Job
---@param buf integer
---@return agent.gen.BufState
local function state_of(job, buf)
  return job.bufs[buf] or M.track(job, buf, 0, vim.api.nvim_buf_line_count(buf) - 1)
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

---@param job  agent.gen.Job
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

--- A second `new file` for the same path would otherwise land as an append,
--- writing the file twice.
---@param job agent.gen.Job
---@param st  agent.gen.BufState
---@return boolean
local function created_here(job, st)
  for _, r in ipairs(job.regions) do
    if r.buf == st.buf and (r.dest.kind == "new" or st.before == "made" or st.before == "absent") then return true end
  end
  return false
end

--- Buffer numbers only grow, so one above `newest` is new.
---@param buf    integer
---@param newest integer the highest buffer number before `buf` was loaded
---@return agent.gen.Before
local function loaded_as(buf, newest)
  if found_as(buf) == "absent" then return buf > newest and "made" or "absent" end
  return vim.bo[buf].modified and "modified" or "present"
end

---@param job agent.gen.Job
---@param abs string
---@return agent.gen.BufState
local function file_state(job, abs)
  local newest = vim.fn.bufnr("$")
  local buf = load_file(abs, job.cwd)
  return job.bufs[buf] or track_as(job, buf, 0, vim.api.nvim_buf_line_count(buf) - 1, loaded_as(buf, newest))
end

---@param job  agent.gen.Job
---@param dest agent.gen.Dest
---@return agent.gen.BufState? st, agent.gen.Dest? landed, string? err
local function resolve_dest(job, dest)
  local path = dest.path
  if not path then return state_of(job, job.buf), dest end
  local abs, err = resolve(job, path)
  if not abs then return nil, nil, err end
  local st = file_state(job, abs)
  if st.before == "modified" and (dest.kind == "after_in" or dest.kind == "replace_in") then
    return nil, nil, path .. " has unsaved changes, so its lines aren't the ones claude read. Save it and ask again"
  end
  if dest.kind ~= "new" then return st, dest end
  if created_here(job, st) then return nil, nil, path .. " was already created by this reply" end
  if not util.is_empty(st.buf) then return st, { kind = "append", path = path } end
  return st, dest
end

---@param job agent.gen.Job
---@return agent.gen.Block[] blocks written at the cursor or selection, in order
function M.here_regions(job)
  return vim.tbl_filter(function (r) return r.dest.kind == "here" end, job.regions)
end

---@param job agent.gen.Job
---@return agent.gen.Block?
local function last_here(job)
  local here = M.here_regions(job)
  return here[#here]
end

---@param job agent.gen.Job
---@param buf integer
---@param row integer
---@return integer row the row itself, or the last row of the block written over it
local function past_regions(job, buf, row)
  for _, r in ipairs(job.regions) do
    if r.buf == buf and r.outcome == "wrote" then
      local first, last = util.pos(buf, job.ns, r.start), util.pos(buf, job.ns, r.stop)
      if row >= first and row <= last then return last end
    end
  end
  return row
end

---@param job  agent.gen.Job
---@param buf  integer
---@param line integer
---@return agent.gen.Region?
local function last_after(job, buf, line)
  for i = #job.regions, 1, -1 do
    local r = job.regions[i]
    local d = r.dest
    if r.buf == buf and (d.kind == "after" or d.kind == "after_in") and d.line == line then return r end
  end
end

---@param region agent.gen.Region
---@return boolean
local function deletes(region)
  return region.takes.kind ~= "nothing" and region.text == ""
end

--- A region that deleted its lines left its start where they were.
---@param job    agent.gen.Job
---@param region agent.gen.Region
---@return integer row a line after the region goes at
local function row_past(job, region)
  if deletes(region) then return (util.pos(region.buf, job.ns, region.start)) end
  return past_regions(job, region.buf, (util.text_pos(region.buf, job.ns, region.stop))) + 1
end

---@param job   agent.gen.Job
---@param taker agent.gen.Taker
---@return agent.gen.Region
local function holder(job, taker)
  if taker.kind == "lines" then return taker.region end
  return last_here(job) or taker.region
end

---@param job  agent.gen.Job
---@param st   agent.gen.BufState
---@param line integer as Claude saw it
---@return integer? row nil when it isn't there, was deleted since, or is past the end after an undo past a reload
local function row_of(job, st, line)
  local id = st.lines[line]
  if not id then return nil end
  local row, _, details = unpack(vim.api.nvim_buf_get_extmark_by_id(st.buf, job.ns, id, { details = true }))
  if details and not details.invalid and row < vim.api.nvim_buf_line_count(st.buf) then return row end
end

---@param job  agent.gen.Job
---@param st   agent.gen.BufState
---@param line integer
---@return integer? row the new line goes at
---@return string? err
local function row_after(job, st, line)
  local prev = last_after(job, st.buf, line)
  if prev then return row_past(job, prev) end
  if line <= 0 then return 0 end
  local taker = st.replaced[line]
  if taker then return row_past(job, holder(job, taker)) end
  local row = row_of(job, st, line)
  if not row then return nil, ("line %d isn't in %s"):format(line, vim.fs.basename(util.buf_name(st.buf))) end
  return past_regions(job, st.buf, row) + 1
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

---@param buf integer
---@param row integer new lines go before it, at the end when it is past that
---@return agent.gen.Room
local function gap_room(buf, row)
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

---@param job   agent.gen.Job
---@param buf   integer
---@param first integer
---@param last  integer inclusive
---@return agent.gen.Block? the first written block on those rows
local function written_on(job, buf, first, last)
  for _, r in ipairs(job.regions) do
    if r.buf == buf and r.outcome == "wrote"
      and first <= util.pos(buf, job.ns, r.stop) and util.pos(buf, job.ns, r.start) <= last then
      return r
    end
  end
end

---@param st   agent.gen.BufState
---@param from integer
---@param to   integer inclusive
---@return agent.gen.Taker? the selection when it took any of them
local function taken_by(st, from, to)
  local found
  for line = from, to do
    local taker = st.replaced[line]
    if taker and taker.kind == "selection" then return taker end
    found = found or taker
  end
  return found
end

--- Where code a block can't overlap is.
---@alias agent.gen.Conflict "selection" | "elsewhere"

---@param job agent.gen.Job
---@param at  agent.gen.Conflict
---@return string why lines overlapping it are refused
local function conflict(job, at)
  if at == "selection" then return "overlap the selection, which an earlier block already replaced" end
  if target.here_label(job.target) == "selection" then return "overlap code this reply already wrote outside the selection" end
  return "overlap code this reply already wrote"
end

---@param job   agent.gen.Job
---@param block agent.gen.Block
---@return agent.gen.Conflict
local function written_at(job, block)
  if block.dest.kind == "here" and target.here_label(job.target) == "selection" then return "selection" end
  return "elsewhere"
end

---@param taker agent.gen.Taker
---@return agent.gen.Conflict
local function taken_at(taker)
  return taker.kind == "selection" and "selection" or "elsewhere"
end

---@param job   agent.gen.Job
---@param st    agent.gen.BufState
---@param first integer
---@param last  integer inclusive
---@return integer[] line numbers as Claude saw them, not yet taken, that are in rows `first`..`last`
local function untaken_in(job, st, first, last)
  local out = {}
  for line in pairs(st.lines) do
    local row = row_of(job, st, line)
    if row and not st.replaced[line] and row >= first and row <= last then table.insert(out, line) end
  end
  return out
end

--- The selection's rows, until a block has replaced them.
---@param job agent.gen.Job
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
---@param job   agent.gen.Job
---@param st    agent.gen.BufState
---@param first integer
---@param last  integer inclusive
---@param label string what the block names, for errors
---@return agent.gen.Placement? placement, string? err
local function replace_selection(job, st, first, last, label)
  local written = written_on(job, st.buf, first, last)
  if written then return nil, ("%s %s"):format(label, conflict(job, written_at(job, written))) end
  return {
    room = replace_room(st.buf, first, last),
    landed = HERE,
    takes = { kind = "selection", lines = untaken_in(job, st, first, last) }
  }
end

--- A block after one that deleted the selection goes where it was.
---@param job  agent.gen.Job
---@param prev agent.gen.Block
---@return agent.gen.Room
local function after_here(job, prev)
  local buf = job.buf
  if prev.outcome == "deleted" and util.is_empty(buf) then return { kind = "inline", row = 0, col = 0 } end
  if prev.outcome == "deleted" then return gap_room(buf, (util.pos(buf, job.ns, prev.start))) end
  local r, c = util.text_pos(buf, job.ns, prev.stop)
  return { kind = "split", row = r, col = c, after = prev.stop }
end

---@param job agent.gen.Job
---@param st  agent.gen.BufState
---@return agent.gen.Placement? placement, string? err
local function place_here(job, st)
  local buf = job.buf
  local prev = last_here(job)
  if prev then return { room = after_here(job, prev), landed = HERE, takes = NOTHING } end
  local a = target.anchor(buf, job.ns, job.target)
  if a.kind == "replace" then return replace_selection(job, st, a.first, a.last, "the selection's lines") end
  local room = a.kind == "gap" and gap_room(buf, a.before) or cursor_room(buf, a.row, a.col)
  return { room = room, landed = HERE, takes = NOTHING }
end

--- A range over the selection replaces it, together with the range's lines
--- outside it, as `@@ selection` would.
---@param job    agent.gen.Job
---@param st     agent.gen.BufState
---@param landed agent.gen.Dest
---@param from   integer 1-based line number as Claude saw it
---@param to     integer inclusive
---@return agent.gen.Placement? placement, string? err
local function replace_lines(job, st, landed, from, to)
  local lines = ("lines %d-%d"):format(from, to)
  if from > to then return nil, lines .. " are backwards" end
  local taker = taken_by(st, from, to)
  if taker then return nil, ("%s %s"):format(lines, conflict(job, taken_at(taker))) end
  local first, last = row_of(job, st, from), row_of(job, st, to)
  if not (first and last) then return nil, ("%s aren't all in %s"):format(lines, vim.fs.basename(util.buf_name(st.buf))) end
  if last < first then return nil, ("%s %s"):format(lines, conflict(job, "elsewhere")) end
  local sel = open_selection(job, st.buf)
  if sel and first <= sel.last and sel.first <= last then
    return replace_selection(job, st, math.min(first, sel.first), math.max(last, sel.last), lines)
  end
  local written = written_on(job, st.buf, first, last)
  if written then return nil, ("%s %s"):format(lines, conflict(job, written_at(job, written))) end
  return { room = replace_room(st.buf, first, last), landed = landed, takes = { kind = "lines", first = from, last = to } }
end

---@param job    agent.gen.Job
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
---@param job       agent.gen.Job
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
    for line = takes.first, takes.last do st.replaced[line] = { kind = "lines", region = region } end
  elseif takes.kind == "selection" then
    for _, line in ipairs(takes.lines) do st.replaced[line] = { kind = "selection", region = region } end
  end
end

--- A block that ended before its first word leaves its lines to later ones.
---@param st     agent.gen.BufState
---@param region agent.gen.Region
local function give_back_lines(st, region)
  region.takes = NOTHING
  for line, taker in pairs(st.replaced) do
    if taker.region == region then st.replaced[line] = nil end
  end
end

--- `new` lands as `append` on a file that has content.
---@param job   agent.gen.Job
---@param dest  agent.gen.Dest
---@param note? string
---@return agent.gen.Region? region, agent.gen.Hunk? hunk, string? err
function M.open_block(job, dest, note)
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

---@param job    agent.gen.Job
---@param region agent.gen.Region
---@param hunk   agent.gen.Hunk
---@param text   string
---@return integer? row where the text now ends, nil when the hunk no longer has the row it goes on
function M.insert(job, region, hunk, text)
  local buf = region.buf
  local r, c = util.mark(buf, job.ns, region.stop)
  if not (r and c and hunks.has_row(hunk, r)) then
    if region.text == "" then give_back_lines(job.bufs[buf], region) end
    return nil
  end
  region.text = region.text .. text
  edit(job.bufs[buf], function ()
    vim.api.nvim_buf_set_text(buf, r, c, r, c, vim.split(text, "\n", { plain = true }))
  end)
  hunks.wrote(hunk)
  return (util.pos(buf, job.ns, region.stop))
end

--- A block that took lines and wrote nothing deletes them, so the empty
--- row left for it goes too.
---@param job    agent.gen.Job
---@param region agent.gen.Region
---@param hunk   agent.gen.Hunk
function M.close(job, region, hunk)
  ---@type agent.gen.Block
  local block = vim.tbl_extend("error", region, {
    outcome = deletes(region) and "deleted" or "wrote"
  })
  table.insert(job.regions, block)
  if not vim.api.nvim_buf_is_loaded(block.buf) then return end
  if block.outcome == "wrote" then
    hunks.settle(hunk)
    return
  end
  hunks.settle_removed(hunk, function ()
    local row = util.pos(block.buf, job.ns, block.start)
    if not hunks.has_row(hunk, row) or util.line(block.buf, row) ~= "" then return end
    edit(job.bufs[block.buf], function () vim.api.nvim_buf_set_lines(block.buf, row, row + 1, false, {}) end)
  end)
end

return M
