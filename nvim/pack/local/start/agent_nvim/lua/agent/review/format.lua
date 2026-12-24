--- Turns a review into the text people and agents read.
---@class AgentReviewFormat
local M = {}

M.HEADING = "# Review comments"

---@param text  string
---@param width integer
---@return string[]
function M.wrap(text, width)
  width = math.max(width, 20)
  local out = {}
  for _, para in ipairs(vim.split(text, "\n", { plain = true })) do
    local line = ""
    for word in para:gmatch("%S+") do
      if line == "" then
        line = word
      elseif #line + 1 + #word <= width then
        line = line .. " " .. word
      else
        out[#out + 1] = line
        line = word
      end
    end
    if line ~= "" or para == "" then out[#out + 1] = line end
  end
  return out
end

---@param comment agent.review.Comment
---@return string
function M.location(comment)
  local anchor = comment.anchor
  if anchor.kind == "file" then return comment.path .. " (whole file)" end
  if #anchor.code < 2 then return ("%s:%d"):format(comment.path, anchor.lnum) end
  return ("%s:%d-%d"):format(comment.path, anchor.lnum, anchor.lnum + #anchor.code - 1)
end

---@param comment agent.review.Comment
---@return string
function M.body(comment)
  local anchor = comment.anchor
  if anchor.kind == "file" then return comment.text end
  local lines = { "```" .. comment.ft }
  vim.list_extend(lines, anchor.code)
  vim.list_extend(lines, { "```", "", comment.text })
  return table.concat(lines, "\n")
end

--- What the agent reads, cut into pages.
---@param notes agent.review.Notes
---@return string[]
function M.pages(notes)
  local intro = M.HEADING .. "\n\n"
  if notes.message then intro = intro .. "## Overview\n\n" .. notes.message .. "\n\n" end
  intro = intro .. "Notes on your recent changes. Please work through each one.\n"
  local pages = {}
  for i, comment in ipairs(notes.comments) do
    pages[i] = ("## %d. %s\n\n%s\n"):format(i, M.location(comment), M.body(comment))
  end
  if notes.message or #pages == 0 then return vim.list_extend({ intro }, pages) end
  pages[1] = M.join({ intro, pages[1] })
  return pages
end

---@param pages string[]
---@return string
function M.join(pages)
  return table.concat(pages, "\n")
end

return M
