--- Which words changed between the lines a hunk replaced and the lines it
--- holds. Pure: no buffers.
---@class AgentGenerateWords
local M = {}

local LINEMATCH = 60

--- Byte ranges in a line, 0-based start, exclusive end.
---@alias agent.gen.Ranges { [1]: integer, [2]: integer }[]

---@alias agent.gen.DiffHunk [integer, integer, integer, integer] start_a, count_a, start_b, count_b

--- Changed ranges by 1-based line index, for paired lines only.
---@class agent.gen.WordDiff
---@field old table<integer, agent.gen.Ranges>
---@field new table<integer, agent.gen.Ranges>

---@class agent.gen.Token
---@field s integer 0-based start byte
---@field e integer exclusive end byte

---@param line string
---@param i    integer 1-based
---@return integer e the last byte of the token starting at `i`
local function token_end(line, i)
  local _, e = line:find("^[%w_]+", i)
  if e then return e end
  _, e = line:find("^%s+", i)
  if e then return e end
  return i + vim.str_utf_end(line, i)
end

--- Words, runs of blanks, and single other characters.
---@param line string
---@return agent.gen.Token[]
local function tokens(line)
  local out, i = {}, 1
  while i <= #line do
    local e = token_end(line, i)
    table.insert(out, { s = i - 1, e = e })
    i = e + 1
  end
  return out
end

---@param list string[]
---@return string
local function as_text(list)
  if #list == 0 then return "" end
  return table.concat(list, "\n") .. "\n"
end

---@param a   string[]
---@param b   string[]
---@param opt? table extra vim.text.diff options
---@return agent.gen.DiffHunk[]
local function indices(a, b, opt)
  return vim.text.diff(as_text(a), as_text(b), vim.tbl_extend("force", { result_type = "indices" }, opt or {})) --[[@as agent.gen.DiffHunk[] ]]
end

---@param line string
---@param toks agent.gen.Token[]
---@return string[]
local function texts(line, toks)
  return vim.tbl_map(function (t) return line:sub(t.s + 1, t.e) end, toks)
end

---@param toks  agent.gen.Token[]
---@param start integer 1-based
---@param count integer
---@return { [1]: integer, [2]: integer }?
local function span(toks, start, count)
  local first, last = toks[start], toks[start + count - 1]
  if count == 0 or not (first and last) then return nil end
  return { first.s, last.e }
end

---@param old string
---@param new string
---@return agent.gen.Ranges old_changed, agent.gen.Ranges new_changed
local function line(old, new)
  local ta, tb = tokens(old), tokens(new)
  local ra, rb = {}, {}
  for _, h in ipairs(indices(texts(old, ta), texts(new, tb))) do
    table.insert(ra, span(ta, h[1], h[2]))
    table.insert(rb, span(tb, h[3], h[4]))
  end
  return ra, rb
end

---@param s string
---@return boolean
local function blank(s)
  return s:match("^%s*$") ~= nil
end

--- Lines diffed with linematch, so a changed line lines up with the one it
--- replaced. Lines with no counterpart are left out, and so are pairs with
--- a blank line, where every word would count as changed.
---@param old string[]
---@param new string[]
---@return agent.gen.WordDiff
function M.diff(old, new)
  local out = { old = {}, new = {} }
  if #old == 0 or #new == 0 then return out end
  for _, h in ipairs(indices(old, new, { linematch = LINEMATCH })) do
    if h[2] == h[4] then
      for k = 0, h[2] - 1 do
        local a, b = h[1] + k, h[3] + k
        local was, is = old[a], new[b]
        if was and is and not (blank(was) or blank(is)) then out.old[a], out.new[b] = line(was, is) end
      end
    end
  end
  return out
end

return M
