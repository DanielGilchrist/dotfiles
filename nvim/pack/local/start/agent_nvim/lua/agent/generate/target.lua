local util = require("agent.generate.util")

---@class AgentGenerateTarget
local M = {}

local FIX_MAX_LINES = 20

---@class agent.gen.InsertTarget
---@field kind "insert"
---@field at   integer

--- New lines above the line the mark is on, which the mark follows.
---@class agent.gen.AboveTarget
---@field kind "above"
---@field at   integer

--- Where a pending deletion took lines out, as a gap point's mark.
---@class agent.gen.GapTarget
---@field kind "gap"
---@field at   integer
---@field edge "above" | "below"

--- `range` is a range mark ending at the start of the row after the lines,
--- with both ends on the left: deleting the last of them shrinks it, and a
--- line joined onto the last stays outside it. A line split off the end of
--- the last one joins it.
---@class agent.gen.ReplaceTarget
---@field kind  "replace"
---@field range integer

--- Positions are extmark ids, so edits made while the prompt is open move them.
---@alias agent.gen.Target agent.gen.InsertTarget | agent.gen.AboveTarget | agent.gen.GapTarget | agent.gen.ReplaceTarget

---@class agent.gen.InsertAnchor
---@field kind "insert"
---@field row  integer
---@field col  integer

--- New lines go before row `before`, which is the line count for a `below` gap.
---@class agent.gen.GapAnchor
---@field kind   "gap"
---@field before integer
---@field edge   "above" | "below"

---@class agent.gen.ReplaceAnchor
---@field kind  "replace"
---@field first integer
---@field last  integer

--- Where a target is now, 0-based.
---@alias agent.gen.Anchor agent.gen.InsertAnchor | agent.gen.GapAnchor | agent.gen.ReplaceAnchor

---@param t agent.gen.Target
---@return string
function M.here_label(t)
  return t.kind == "replace" and "selection" or "cursor"
end

---@param t agent.gen.InsertTarget | agent.gen.AboveTarget | agent.gen.GapTarget | agent.gen.ReplaceTarget
---@return integer extmark id on the target's first row
function M.first_id(t)
  if t.kind == "replace" then return t.range end
  return t.at
end

---@param buf   integer
---@param ns    integer
---@param range integer
---@return integer first, integer end_row, integer end_col where the range starts and ends
local function range_rows(buf, ns, range)
  local first, _, details = unpack(vim.api.nvim_buf_get_extmark_by_id(buf, ns, range, { details = true }))
  local end_row, end_col = details and details.end_row, details and details.end_col
  assert(first and end_row and end_col, "agent: generation anchor lost")
  return first, end_row, end_col
end

--- A range whose lines were all deleted leaves a gap where they were. One
--- that ends partway along its first row had the next line joined onto its
--- only line, which still holds the selected text.
---@param buf   integer
---@param ns    integer
---@param range integer
---@return agent.gen.Anchor
local function lines_anchor(buf, ns, range)
  local first, end_row, end_col = range_rows(buf, ns, range)
  if end_row > first then return { kind = "replace", first = first, last = end_row - 1 } end
  if end_col > 0 then return { kind = "replace", first = first, last = first } end
  return { kind = "gap", before = first, edge = util.gap_point(buf, first).edge }
end

---@param buf integer
---@param ns  integer
---@param t   agent.gen.InsertTarget | agent.gen.AboveTarget | agent.gen.GapTarget | agent.gen.ReplaceTarget
---@return agent.gen.InsertAnchor | agent.gen.GapAnchor | agent.gen.ReplaceAnchor
function M.anchor(buf, ns, t)
  if t.kind == "insert" then
    local row, col = util.text_pos(buf, ns, t.at)
    return { kind = "insert", row = row, col = col }
  end
  if t.kind == "above" then return { kind = "gap", before = (util.text_pos(buf, ns, t.at)), edge = "above" } end
  if t.kind == "gap" then
    local pos = t.edge == "below" and util.text_pos or util.pos
    return { kind = "gap", before = util.gap_before(t.edge, (pos(buf, ns, t.at))), edge = t.edge }
  end
  return lines_anchor(buf, ns, t.range)
end

---@param a agent.gen.InsertAnchor | agent.gen.GapAnchor | agent.gen.ReplaceAnchor
---@return integer first, integer last 0-based, inclusive: the rows it is on or, for a gap, next to
function M.rows(a)
  if a.kind == "insert" then return a.row, a.row end
  if a.kind == "gap" then
    local row = a.edge == "below" and a.before - 1 or a.before
    return row, row
  end
  return a.first, a.last
end

---@param buf    integer
---@param ns     integer
---@param before integer 0-based, up to the line count
---@return agent.gen.Target
function M.gap(buf, ns, before)
  local p = util.gap_point(buf, before)
  local id = vim.api.nvim_buf_set_extmark(buf, ns, p.row, p.col, { right_gravity = util.gap_gravity(p.edge) })
  return { kind = "gap", at = id, edge = p.edge }
end

---@param buf   integer
---@param ns    integer
---@param first integer 0-based
---@param last  integer 0-based, inclusive
---@return agent.gen.ReplaceTarget
local function replace_lines(buf, ns, first, last)
  return {
    kind = "replace",
    range = vim.api.nvim_buf_set_extmark(buf, ns, first, 0, {
      end_row = last + 1,
      end_col = 0,
      right_gravity = false,
      end_right_gravity = false,
      strict = false
    })
  }
end

--- Lines put in right above the target's are inside its range until it starts
--- further down.
---@param buf   integer
---@param ns    integer
---@param t     agent.gen.ReplaceTarget
---@param first integer 0-based
function M.start_at(buf, ns, t, first)
  local _, end_row = range_rows(buf, ns, t.range)
  vim.api.nvim_buf_del_extmark(buf, ns, t.range)
  t.range = replace_lines(buf, ns, first, end_row - 1).range
end

---@return boolean
function M.in_visual()
  local mode = vim.fn.mode()
  return mode == "v" or mode == "V" or mode == "\22"
end

---@param buf integer
---@param ns  integer
---@return agent.gen.Target
local function selection(buf, ns)
  local s, e = vim.fn.line("v") - 1, vim.fn.line(".") - 1
  if s > e then s, e = e, s end
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  return replace_lines(buf, ns, s, e)
end

--- With nothing but indent before the cursor on a line of code, new code gets
--- a line of its own above, as it would be joined onto that line otherwise.
---@param buf integer
---@param ns  integer
---@return agent.gen.Target
local function cursor(buf, ns)
  local cur = vim.api.nvim_win_get_cursor(0)
  local row, col = cur[1] - 1, cur[2]
  local first = util.line(buf, row):find("%S")
  local above = first ~= nil and col < first
  local at = vim.api.nvim_buf_set_extmark(buf, ns, row, col, { right_gravity = above or col == 0 })
  return above and { kind = "above", at = at } or { kind = "insert", at = at }
end

--- The cursor row through the end of the diagnostics that start on it, so a
--- long diagnostic can't make the fix rewrite half the file.
---@param buf integer
---@param ns  integer
---@param fix agent.gen.FixRequest
---@return agent.gen.Target
local function fix_lines(buf, ns, fix)
  local last = fix.row
  for _, d in ipairs(fix.diagnostics) do last = math.max(last, util.diagnostic_last_row(d)) end
  last = math.min(last, fix.row + FIX_MAX_LINES - 1, vim.api.nvim_buf_line_count(buf) - 1)
  return replace_lines(buf, ns, fix.row, last)
end

---@param buf integer
---@param ns  integer
---@param at  agent.gen.HereFollow | agent.gen.LinesFollow | agent.gen.GapFollow
---@return agent.gen.Target
local function follow(buf, ns, at)
  if at.kind == "here" then return cursor(buf, ns) end
  if at.kind == "lines" then return replace_lines(buf, ns, at.first, at.last) end
  return M.gap(buf, ns, at.before)
end

---@param buf     integer
---@param ns      integer
---@param request agent.gen.AskRequest | agent.gen.FixRequest | agent.gen.FollowUpRequest
---@return agent.gen.Target
function M.for_request(buf, ns, request)
  if request.kind == "fix" then return fix_lines(buf, ns, request) end
  if M.in_visual() then return selection(buf, ns) end
  if request.kind == "follow_up" then return follow(buf, ns, request.at) end
  return cursor(buf, ns)
end

return M
