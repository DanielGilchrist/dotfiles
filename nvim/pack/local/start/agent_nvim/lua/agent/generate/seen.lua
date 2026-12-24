local util = require("agent.generate.util")

--- Where the lines of a file as Claude read it are in its buffer, which may
--- have unsaved changes or hold another version of the file. No buffers.
---@class AgentGenerateSeen
local M = {}

--- How another file's buffer differs from what Claude read.
---@class agent.gen.Apart
---@field rows  table<integer, integer> 0-based, by line number as Claude read it: the lines still there, in order
---@field count integer how many lines Claude read
---@field why   agent.gen.ApartWhy

--- What lines that aren't there are put down to. `unsaved`: changes of the
--- user's. `pending`: unsaved ones with hunks of an earlier reply. `changed`:
--- the file did after Claude read it. `stale`: the buffer is what is old.
---@alias agent.gen.ApartWhy "unsaved" | "pending" | "changed" | "stale"

---@param abs string
---@return string the same for every path to the file
function M.key(abs)
  return vim.uv.fs_realpath(abs) or abs
end

---@param abs string
---@return string? bytes nil when there is no such file
function M.snapshot(abs)
  local stat = vim.uv.fs_stat(abs)
  if not (stat and stat.type == "file") then return nil end
  local file = io.open(abs, "rb")
  if not file then return nil end
  local bytes = file:read("*a")
  file:close()
  return bytes
end

--- Line breaks may differ between the two.
---@param lines string[]
---@return string[]
local function without_cr(lines)
  return vim.tbl_map(function (l) return (l:gsub("\r$", "")) end, lines)
end

--- Converted before it is split, as a line break in UTF-16 is two bytes.
---@param bytes string
---@param enc   string a `fileencoding`
---@return string[]
local function lines_of(bytes, enc)
  local text = (enc == "" or enc == "utf-8") and bytes or vim.iconv(bytes, enc, "utf-8") or bytes
  text = text:gsub("^\239\187\191", ""):gsub("\n$", "")
  return vim.split(text, "\n", { plain = true })
end

---@param old string[]
---@param new string[]
---@return table<integer, integer> rows 0-based in `new`, by 1-based line of `old`
local function kept(old, new)
  local rows, line, by = {}, 1, -1
  for _, h in ipairs(util.diff(old, new)) do
    local above = h[2] == 0 and h[1] or h[1] - 1
    for l = line, above do rows[l] = l + by end
    line, by = above + h[2] + 1, by + h[4] - h[2]
  end
  for l = line, #old do rows[l] = l + by end
  return rows
end

---@param read string? the file's bytes as Claude read them, nil when there was no such file
---@param enc  string the buffer's `fileencoding`
---@param now  string[] the buffer's lines
---@param why  agent.gen.ApartWhy
---@return agent.gen.Apart
function M.map(read, enc, now, why)
  local lines = read and without_cr(lines_of(read, enc)) or {}
  return { rows = kept(lines, without_cr(now)), count = #lines, why = why }
end

---@param dest agent.gen.Dest
---@return integer? first, integer? last the lines it names, nil for one that goes by none
local function named(dest)
  if dest.kind == "after_in" and dest.line > 0 then return dest.line, dest.line end
  if dest.kind == "replace_in" then return dest.first, dest.last end
end

---@param apart agent.gen.Apart
---@param dest  agent.gen.Dest
---@return boolean whether the lines it names are gone since Claude read them, or have others between them now
function M.lost(apart, dest)
  local first, last = named(dest)
  if not (first and last) then return false end
  if first < 1 or last > apart.count then return apart.why == "unsaved" or apart.why == "pending" end
  local top = apart.rows[first]
  if not top then return true end
  for by = 1, last - first do
    if apart.rows[first + by] ~= top + by then return true end
  end
  return false
end

return M
