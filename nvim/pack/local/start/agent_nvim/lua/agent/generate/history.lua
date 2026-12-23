local util = require("agent.generate.util")

--- What `follow_up` continues from, per buffer.
---@class AgentGenerateHistory
local M = {}

local MAX_TURNS = 3
local NS = vim.api.nvim_create_namespace("agent_followup_span")

---@class agent.gen.Turn
---@field ask   string
---@field reply string the edit blocks rebuilt from what reached the buffers: headers name where each landed

---@class agent.gen.Record
---@field turns agent.gen.Turn[] oldest first
---@field span? integer extmark id in NS over what the last turn to land in this buffer wrote

--- A span is an extmark, so it follows later edits. `gone` is one whose text was deleted.
---@alias agent.gen.FollowSpan agent.gen.NoSpan | agent.gen.GoneSpan | agent.gen.SpanAt

---@class agent.gen.NoSpan
---@field kind "none"

---@class agent.gen.GoneSpan
---@field kind "gone"

---@class agent.gen.SpanAt
---@field kind  "at"
---@field first integer
---@field last  integer

---@class agent.gen.Span
---@field start_row integer
---@field start_col integer
---@field end_row   integer
---@field end_col   integer exclusive

---@type table<integer, agent.gen.Record>
local records = {}

---@param buf integer
---@return agent.gen.Record?
function M.get(buf)
  return records[buf]
end

---@param buf integer
---@return agent.gen.Record
local function create(buf)
  local record = { turns = {} }
  records[buf] = record
  vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    buffer = buf,
    once = true,
    callback = function () records[buf] = nil end
  })
  return record
end

---@param buf  integer
---@param span agent.gen.Span
---@return integer
local function mark(buf, span)
  vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
  return vim.api.nvim_buf_set_extmark(buf, NS, span.start_row, span.start_col, {
    end_row = span.end_row,
    end_col = span.end_col,
    right_gravity = false,
    end_right_gravity = true,
    invalidate = true
  })
end

---@param buf   integer
---@param turn  agent.gen.Turn
---@param span? agent.gen.Span what the turn wrote in `buf`: nil when it landed elsewhere, which keeps the last span
function M.record(buf, turn, span)
  local record = records[buf] or create(buf)
  table.insert(record.turns, turn)
  while #record.turns > MAX_TURNS do table.remove(record.turns, 1) end
  if span then record.span = mark(buf, span) end
end

---@param buf integer
---@param row integer
---@return boolean
local function blank(buf, row)
  return util.line(buf, row):match("^%s*$") ~= nil
end

--- Leading blank lines are left out: they separate a block placed after
--- existing code, and replacing them would join the two.
---@param buf integer
---@return agent.gen.FollowSpan
function M.span(buf)
  local record = records[buf]
  if not (record and record.span) then return { kind = "none" } end
  local m = vim.api.nvim_buf_get_extmark_by_id(buf, NS, record.span, { details = true })
  local details = m[3]
  if not (m[1] and details and details.end_row) or details.invalid then return { kind = "gone" } end
  local first, last = m[1], util.last_row(m[1], details.end_row, details.end_col or 0)
  while first < last and blank(buf, first) do first = first + 1 end
  return { kind = "at", first = first, last = last }
end

return M
