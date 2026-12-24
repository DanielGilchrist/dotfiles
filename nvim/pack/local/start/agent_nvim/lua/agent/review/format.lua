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

---@class agent.review.Located
---@field comment agent.review.Comment
---@field place   agent.review.Place

--- Where a comment is in the file as it is on disk.
---@class agent.review.FilePlace
---@field kind "file" | "found" | "outdated" | "unsaved" With `unsaved`, its lines are only in unsaved changes, and these a guess
---@field lnum integer
---@field last integer

---@class agent.review.Sent
---@field comment agent.review.Comment
---@field place   agent.review.FilePlace

---@type table<string, string?>
local LABELS = { outdated = " (outdated)", unsaved = " (unsaved)" }

---@type table<string, string?>
local WHY = {
  outdated = "This code has changed or is gone since the comment, so its line number is a guess. It was:\n",
  unsaved = "This code is in unsaved changes in the editor and not in the file, so its line number is a guess. It is:\n"
}

---@param path  string
---@param place agent.review.Place | agent.review.FilePlace
---@return string
function M.location(path, place)
  if place.kind == "file" then return path .. " (whole file)" end
  local lines = place.last > place.lnum and ("%d-%d"):format(place.lnum, place.last) or place.lnum
  return ("%s:%s%s"):format(path, lines, LABELS[place.kind] or "")
end

---@param located agent.review.Located | agent.review.Sent
---@return string
function M.body(located)
  local comment = located.comment
  local anchor = comment.anchor
  if anchor.kind == "file" then return comment.text end
  local lines = { "```" .. comment.ft }
  local why = WHY[located.place.kind]
  if why then table.insert(lines, 1, why) end
  vim.list_extend(lines, anchor.code)
  vim.list_extend(lines, { "```", "", comment.text })
  return table.concat(lines, "\n")
end

--- What the agent reads, cut into pages.
---@param comments agent.review.Sent[]
---@param message  string?
---@return string[]
function M.pages(comments, message)
  local intro = M.HEADING .. "\n\n"
  if message then intro = intro .. "## Overview\n\n" .. message .. "\n\n" end
  intro = intro .. "Notes on your recent changes. Please work through each one.\n"
  local pages = {}
  for i, located in ipairs(comments) do
    pages[i] = ("## %d. %s\n\n%s\n"):format(i, M.location(located.comment.path, located.place), M.body(located))
  end
  if message or #pages == 0 then return vim.list_extend({ intro }, pages) end
  pages[1] = M.join({ intro, pages[1] })
  return pages
end

---@param pages string[]
---@return string
function M.join(pages)
  return table.concat(pages, "\n")
end

return M
