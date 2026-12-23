local config = require("agent.config")
local util = require("agent.generate.util")
local words = require("agent.generate.words")
require("agent.generate.highlights")

--- How hunks look: their marks, the lines they removed, their notes and
--- key hint, and the words they changed. The hunk marks are also where
--- hunks are, which `agent.generate.hunks` reads.
---@class AgentGenerateDecor
local M = {}

M.HUNKS = vim.api.nvim_create_namespace("agent_generate_hunks")
M.DECOR = vim.api.nvim_create_namespace("agent_generate_hunk_decor")
--- Above the hunk's own highlight, which has the default priority.
local WORD_PRIORITY = 4200
local SIGN = "▎"

---@alias agent.gen.Chunk { [1]: string, [2]: string }

--- Tabs become the spaces they take up from display column `col`, as
--- virtual lines show a tab as a single cell.
---@param text string
---@param col  integer
---@param ts   integer
---@return string text, integer col where it ends
local function expand(text, col, ts)
  local out = {}
  for piece, tab in text:gmatch("([^\t]*)(\t?)") do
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

---@param buf   integer
---@param first integer
---@param stop  integer
---@param virt  agent.gen.Chunk[][]
---@param start "stays" | "pushed" whether text inserted at its start row goes inside it or above it
---@param id?   integer the mark to move; nil makes a new one
---@return integer id
local function mark_lines(buf, first, stop, virt, start, id)
  return vim.api.nvim_buf_set_extmark(buf, M.HUNKS, first, 0, {
    id = id,
    end_row = stop,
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

--- Rows `first`..`stop` being written, over the lines in `original`.
---@param buf      integer
---@param first    integer
---@param stop     integer
---@param original string[]
---@return integer id
function M.writing(buf, first, stop, original)
  return mark_lines(buf, first, stop, replaced(buf, original), "stays")
end

---@class agent.gen.LinesDecor
---@field label      integer extmark id in DECOR: the notes and key hint at the end of its first row
---@field word_marks integer[] extmark ids in DECOR over the words it changed

--- Changed words are worked out here, once the hunk's text is final.
---@param buf      integer
---@param id       integer the hunk mark it takes over
---@param first    integer
---@param stop     integer
---@param original string[]
---@param notes    string[]
---@return agent.gen.LinesDecor
function M.lines(buf, id, first, stop, original, notes)
  local current = stop > first and vim.api.nvim_buf_get_lines(buf, first, stop, false) or {}
  local diff = words.diff(original, current)
  mark_lines(buf, first, stop, replaced(buf, original, diff.old), "pushed", id)
  return {
    label = vim.api.nvim_buf_set_extmark(buf, M.DECOR, first, 0, { virt_text = label(notes, false), virt_text_pos = "eol" }),
    word_marks = mark_words(buf, first, diff.new)
  }
end

---@param buf      integer
---@param id       integer
---@param point    agent.gen.GapPoint
---@param original string[]
---@param notes    string[] shown after its first removed line
---@param hinted   boolean
function M.deletion(buf, id, point, original, notes, hinted)
  local virt = removed(buf, original)
  if virt[1] then vim.list_extend(virt[1], label(notes, hinted)) end
  vim.api.nvim_buf_set_extmark(buf, M.HUNKS, point.row, point.col, {
    id = id,
    right_gravity = util.gap_gravity(point.edge),
    virt_lines = virt,
    virt_lines_above = point.edge == "above",
    sign_text = SIGN,
    sign_hl_group = "AgentGenerateHunkSign"
  })
end

--- Redraws its notes, with the key hint or without, where it is now.
---@param h      agent.gen.LinesHunk | agent.gen.DeletionHunk
---@param hinted boolean
function M.draw(h, hinted)
  if h.kind == "lines" then
    local row = vim.api.nvim_buf_get_extmark_by_id(h.buf, M.DECOR, h.label, {})[1]
    vim.api.nvim_buf_set_extmark(h.buf, M.DECOR, row, 0, {
      id = h.label,
      virt_text = label(h.notes, hinted),
      virt_text_pos = "eol"
    })
    return
  end
  local at = vim.api.nvim_buf_get_extmark_by_id(h.buf, M.HUNKS, h.id, {})
  M.deletion(h.buf, h.id, { edge = h.edge, row = at[1], col = at[2] }, h.original, h.notes, hinted)
end

---@param h agent.gen.WritingHunk | agent.gen.LinesHunk | agent.gen.DeletionHunk
function M.clear(h)
  pcall(vim.api.nvim_buf_del_extmark, h.buf, M.HUNKS, h.id)
  if h.kind == "lines" then
    for _, id in ipairs(vim.list_extend({ h.label }, h.word_marks)) do pcall(vim.api.nvim_buf_del_extmark, h.buf, M.DECOR, id) end
  end
end

---@param buf integer
function M.clear_buf(buf)
  pcall(vim.api.nvim_buf_clear_namespace, buf, M.HUNKS, 0, -1)
  pcall(vim.api.nvim_buf_clear_namespace, buf, M.DECOR, 0, -1)
end

return M
