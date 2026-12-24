---@class AgentGenerateUtil
local M = {}

---@param buf integer
---@param ns  integer
---@param id  integer
---@return integer? row, integer? col nil when the buffer or the mark is gone
function M.mark(buf, ns, id)
  if not vim.api.nvim_buf_is_valid(buf) then return nil, nil end
  local p = vim.api.nvim_buf_get_extmark_by_id(buf, ns, id, {})
  return p[1], p[2]
end

--- Deleting the last lines leaves their marks on the row past the end, which
--- lines can go before but has no text.
---@param buf integer
---@param ns  integer
---@param id  integer
---@return integer? row, integer? col a place in the text, nil when the buffer or the mark is gone
function M.text_pos_opt(buf, ns, id)
  local row, col = M.mark(buf, ns, id)
  if not row or row < vim.api.nvim_buf_line_count(buf) then return row, col end
  return row - 1, #M.line(buf, row - 1)
end

---@param buf integer
---@param ns  integer
---@param id  integer
---@return integer row, integer col the row may be the one past the end
function M.pos(buf, ns, id)
  local row, col = M.mark(buf, ns, id)
  assert(row and col, "agent: generation anchor lost")
  return row, col
end

---@param buf integer
---@param ns  integer
---@param id  integer
---@return integer row, integer col a place in the text
function M.text_pos(buf, ns, id)
  local row, col = M.text_pos_opt(buf, ns, id)
  assert(row and col, "agent: generation anchor lost")
  return row, col
end

--- A range ending at column 0 of a later row doesn't touch that row.
---@param start_row integer
---@param end_row   integer
---@param end_col   integer
---@return integer
function M.last_row(start_row, end_row, end_col)
  if end_row > start_row and end_col == 0 then return end_row - 1 end
  return end_row
end

---@param d vim.Diagnostic
---@return integer
function M.diagnostic_last_row(d)
  return M.last_row(d.lnum, d.end_lnum or d.lnum, d.end_col or d.col)
end

--- Where lines taken out before row `before` went, as a point a mark can
--- hold: the start of that row, or past the last row the end of the last
--- one, so lines opened above it or inserted at it don't carry it along.
---@class agent.gen.GapPoint
---@field edge "above" | "below"
---@field row  integer
---@field col  integer

---@param buf    integer
---@param before integer 0-based, up to the line count
---@return agent.gen.GapPoint
function M.gap_point(buf, before)
  local count = vim.api.nvim_buf_line_count(buf)
  if before < count then return { edge = "above", row = before, col = 0 } end
  local last = vim.api.nvim_buf_get_lines(buf, count - 1, count, false)[1]
  return { edge = "below", row = count - 1, col = #last }
end

---@param edge "above" | "below"
---@return boolean right_gravity
function M.gap_gravity(edge)
  return edge == "below"
end

---@param edge "above" | "below"
---@param row  integer the row a gap point's mark is on
---@return integer before the row new lines go before
function M.gap_before(edge, row)
  if edge == "below" then return row + 1 end
  return row
end

---@param buf integer
---@param row integer 0-based
---@return string empty when there is no such row
function M.line(buf, row)
  return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

---@param list string[]
---@return string each ending in a newline, for `vim.text.diff`
function M.as_text(list)
  if #list == 0 then return "" end
  return table.concat(list, "\n") .. "\n"
end

---@alias agent.gen.DiffHunk [integer, integer, integer, integer] start_a, count_a, start_b, count_b

---@param a    string[]
---@param b    string[]
---@param opt? table extra vim.text.diff options
---@return agent.gen.DiffHunk[]
function M.diff(a, b, opt)
  return vim.text.diff(M.as_text(a), M.as_text(b), vim.tbl_extend("force", { result_type = "indices" }, opt or {})) --[[@as agent.gen.DiffHunk[] ]]
end

---@param hunks agent.gen.DiffHunk[]
---@param count integer how many lines the old side has
---@return fun(): integer?, integer? each line in no hunk, by its number on both sides
function M.same(hunks, count)
  local line, by, i = 0, 0, 1
  return function ()
    line = line + 1
    local h = hunks[i]
    while h and line > (h[2] == 0 and h[1] or h[1] - 1) do
      line, by, i = line + h[2], by + h[4] - h[2], i + 1
      h = hunks[i]
    end
    if line <= count then return line, line + by end
  end
end

---@param buf integer
---@return boolean
function M.is_empty(buf)
  return vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
end

--- A buffer with no lines still shows an empty row, which one with a single
--- blank line looks like.
---@param buf integer
---@return boolean
function M.has_no_lines(buf)
  return M.is_empty(buf) and vim.api.nvim_buf_call(buf, vim.fn.wordcount).bytes == 0
end

local NOTE_CHARS = 70

---@param note string
---@return string
local function shorten(note)
  if vim.fn.strchars(note) <= NOTE_CHARS then return note end
  return vim.fn.strcharpart(note, 0, NOTE_CHARS - 1) .. "…"
end

---@param notes string[]
---@return string each cut to fit, joined
function M.notes(notes)
  return table.concat(vim.tbl_map(shorten, notes), " · ")
end

---@param buf integer
---@return string
function M.buf_name(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= "" and vim.fn.fnamemodify(name, ":~:.") or "[No Name]"
end

---@class agent.gen.KeyMap
---@field lhs  string
---@field rhs  fun()
---@field desc string

--- Maps the keys in normal mode in `buf`, returning what they were so
--- `restore_keys` can put the user's own buffer-local maps back.
---@param buf  integer
---@param maps agent.gen.KeyMap[]
---@return table<string, table> saved
function M.map_keys(buf, maps)
  local saved = {}
  vim.api.nvim_buf_call(buf, function ()
    for _, m in ipairs(maps) do
      saved[m.lhs] = vim.fn.maparg(m.lhs, "n", false, true)
      vim.keymap.set("n", m.lhs, m.rhs, { buffer = buf, desc = m.desc })
    end
  end)
  return saved
end

---@param buf   integer
---@param saved table<string, table> from `map_keys`
function M.restore_keys(buf, saved)
  vim.api.nvim_buf_call(buf, function ()
    for lhs, map in pairs(saved) do
      pcall(vim.keymap.del, "n", lhs, { buffer = buf })
      if map.buffer == 1 then vim.fn.mapset("n", false, map) end
    end
  end)
end

return M
