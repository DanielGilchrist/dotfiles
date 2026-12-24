local config = require("agent.config")
local util = require("agent.generate.util")
local words = require("agent.generate.words")
require("agent.generate.highlights")

--- How hunks look: their marks, the lines they removed, their notes and
--- key hint, and the words they changed.
---@class AgentGenerateDecor
local M = {}

M.HUNKS = vim.api.nvim_create_namespace("agent_generate_hunks")
M.DECOR = vim.api.nvim_create_namespace("agent_generate_hunk_decor")
--- Above the hunk's own highlight, which has the default priority.
local WORD_PRIORITY = 4200
local SIGN = "▎"

---@alias agent.gen.Chunk { [1]: string, [2]: string }

--- Tabs become the spaces they take up from display column `col`, as
--- virtual lines show a tab as a single cell, and a NUL what a buffer shows.
---@param text string
---@param col  integer
---@param ts   integer
---@return string text, integer col where it ends
local function expand(text, col, ts)
  local out = {}
  for piece, tab in text:gsub("%z", "^@"):gmatch("([^\t]*)(\t?)") do
    table.insert(out, piece)
    col = col + vim.fn.strdisplaywidth(piece)
    if tab ~= "" then
      local n = ts - col % ts
      table.insert(out, (" "):rep(n))
      col = col + n
    end
  end
  return table.concat(out), col
end

---@param buf     integer
---@param line    string
---@param ranges? agent.gen.Ranges the changed words
---@return agent.gen.Chunk[]
local function removed_line(buf, line, ranges)
  local ts = vim.bo[buf].tabstop
  local out, at, col = {}, 0, 0
  ---@param from integer
  ---@param to   integer
  ---@param hl   string
  local function add(from, to, hl)
    local text
    text, col = expand(line:sub(from + 1, to), col, ts)
    table.insert(out, { text, hl })
  end
  for _, r in ipairs(ranges or {}) do
    if r[1] > at then add(at, r[1], "AgentGenerateRemoved") end
    add(r[1], r[2], "AgentGenerateRemovedChanged")
    at = r[2]
  end
  if at < #line or #out == 0 then add(at, #line, "AgentGenerateRemoved") end
  return out
end

---@param buf      integer
---@param original string[]
---@param ranges?  table<integer, agent.gen.Ranges> changed words by line index
---@return agent.gen.Chunk[][]
local function removed(buf, original, ranges)
  local out = {}
  for i, line in ipairs(original) do table.insert(out, removed_line(buf, line, ranges and ranges[i])) end
  return out
end

--- A lone blank line replaced is the empty row the cursor was on: not worth showing.
---@param buf      integer
---@param original string[]
---@param ranges?  table<integer, agent.gen.Ranges>
---@return agent.gen.Chunk[][]
local function replaced(buf, original, ranges)
  if #original == 1 and original[1]:match("^%s*$") then return {} end
  return removed(buf, original, ranges)
end

--- `b` without the key names it shares with `a`: `<leader>aX` after
--- `<leader>aY` is `aX`.
---@param a string
---@param b string
---@return string
local function after_shared(a, b)
  local shared = 0
  for i = 1, math.min(#a, #b) do
    if a:sub(i, i) ~= b:sub(i, i) then break end
    if a:sub(i, i) == ">" then shared = i end
  end
  return b:sub(shared + 1)
end

---@return string
local function hint()
  local keys = config.generate.keys
  return ("  %s accept all · %s decline all · %s/%s this hunk"):format(
    keys.accept_all, keys.decline_all, keys.accept, after_shared(keys.accept, keys.decline))
end

---@param notes  string[]
---@param hinted boolean
---@return agent.gen.Chunk[]
local function label(notes, hinted)
  local out = {}
  if #notes > 0 then table.insert(out, { " " .. util.notes(notes), "AgentGenerateNote" }) end
  if hinted then table.insert(out, { hint(), "AgentGenerateHint" }) end
  return out
end

---@param buf    integer
---@param first  integer
---@param ranges table<integer, agent.gen.Ranges> by line index from `first`
---@return integer[] ids
local function mark_words(buf, first, ranges)
  local ids = {}
  for i, line_ranges in pairs(ranges) do
    for _, r in ipairs(line_ranges) do
      table.insert(ids, vim.api.nvim_buf_set_extmark(buf, M.DECOR, first + i - 1, r[1], {
        end_col = r[2],
        hl_group = "AgentGenerateChanged",
        priority = WORD_PRIORITY
      }))
    end
  end
  return ids
end

--- The marks one hunk is drawn with.
---@class agent.gen.Drawn
---@field of     agent.gen.Placed what they show
---@field mark   integer extmark id in HUNKS, over its rows or at its gap
---@field label? integer extmark id in DECOR: the notes and key hint at the end of its first row
---@field words  integer[] extmark ids in DECOR over the words it changed

---@param s     agent.gen.Placed
---@param virt  agent.gen.Chunk[][]
---@param start "stays" | "pushed" whether text inserted at its start row goes inside it or above it
---@param id?   integer the mark to move, nil makes a new one
---@return integer id
local function mark_lines(s, virt, start, id)
  return vim.api.nvim_buf_set_extmark(s.hunk.buf, M.HUNKS, s.first, 0, {
    id = id,
    end_row = s.stop,
    end_col = 0,
    right_gravity = start == "pushed",
    end_right_gravity = false,
    hl_group = "AgentGenerate",
    hl_eol = true,
    virt_lines = virt,
    virt_lines_above = true,
    sign_text = SIGN,
    sign_hl_group = "AgentGenerateHunkSign"
  })
end

---@param s      agent.gen.Placed
---@param hinted boolean
---@param id?    integer
---@return integer id
local function mark_gap(s, hinted, id)
  local buf = s.hunk.buf
  local virt = removed(buf, s.original)
  if virt[1] then vim.list_extend(virt[1], label(s.notes, hinted)) end
  local point = util.gap_point(buf, s.first)
  return vim.api.nvim_buf_set_extmark(buf, M.HUNKS, point.row, point.col, {
    id = id,
    right_gravity = util.gap_gravity(point.edge),
    virt_lines = virt,
    virt_lines_above = point.edge == "above",
    sign_text = SIGN,
    sign_hl_group = "AgentGenerateHunkSign"
  })
end

---@param s      agent.gen.Placed
---@param hinted boolean
---@param id?    integer
---@return integer id
local function mark_label(s, hinted, id)
  return vim.api.nvim_buf_set_extmark(s.hunk.buf, M.DECOR, s.first, 0, {
    id = id,
    virt_text = label(s.notes, hinted),
    virt_text_pos = "eol"
  })
end

---@param buf   integer
---@param drawn agent.gen.Drawn
local function clear_words(buf, drawn)
  if drawn.label then vim.api.nvim_buf_del_extmark(buf, M.DECOR, drawn.label) end
  for _, id in ipairs(drawn.words) do vim.api.nvim_buf_del_extmark(buf, M.DECOR, id) end
end

--- The words it changed are only worked out once Claude has written it.
---@param s      agent.gen.Placed
---@param hinted boolean with the key hint
---@param was?   agent.gen.Drawn the marks to reuse
---@return agent.gen.Drawn
function M.draw(s, hinted, was)
  local buf, id = s.hunk.buf, was and was.mark
  if was then clear_words(buf, was) end
  if s.kind == "deletion" then return { of = s, mark = mark_gap(s, hinted, id), words = {} } end
  if s.kind == "writing" then return { of = s, mark = mark_lines(s, replaced(buf, s.original), "stays", id), words = {} } end
  local diff = words.diff(s.original, vim.api.nvim_buf_get_lines(buf, s.first, s.stop, false))
  return {
    of = s,
    mark = mark_lines(s, replaced(buf, s.original, diff.old), "pushed", id),
    label = mark_label(s, hinted),
    words = mark_words(buf, s.first, diff.new)
  }
end

---@param s     agent.gen.Placed
---@param drawn agent.gen.Drawn
---@return boolean whether its marks still show it, where it is
function M.fits(s, drawn)
  local of = drawn.of
  if of.kind ~= s.kind or not vim.deep_equal({ of.original, of.notes }, { s.original, s.notes }) then return false end
  local m = vim.api.nvim_buf_get_extmark_by_id(s.hunk.buf, M.HUNKS, drawn.mark, { details = true })
  local d = m[3]
  if not d then return false end
  if s.kind ~= "deletion" then
    return m[1] == s.first and m[2] == 0 and d.end_row == s.stop and d.end_col == 0
  end
  local point = util.gap_point(s.hunk.buf, s.first)
  return d.end_row == nil and m[1] == point.row and m[2] == point.col and d.virt_lines_above == (point.edge == "above")
end

--- Adds the key hint to its notes, or takes it away.
---@param s      agent.gen.Placed
---@param drawn  agent.gen.Drawn
---@param hinted boolean
function M.hint(s, drawn, hinted)
  if s.kind == "deletion" then
    mark_gap(s, hinted, drawn.mark)
  elseif drawn.label then
    mark_label(s, hinted, drawn.label)
  end
end

---@param buf   integer
---@param drawn agent.gen.Drawn
function M.clear(buf, drawn)
  clear_words(buf, drawn)
  vim.api.nvim_buf_del_extmark(buf, M.HUNKS, drawn.mark)
end

---@param buf integer
function M.clear_buf(buf)
  pcall(vim.api.nvim_buf_clear_namespace, buf, M.HUNKS, 0, -1)
  pcall(vim.api.nvim_buf_clear_namespace, buf, M.DECOR, 0, -1)
end

return M
