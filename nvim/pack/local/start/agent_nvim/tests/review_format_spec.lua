local t = require("t")
local format = require("agent.review.format")

---@param path   string
---@param anchor agent.review.WholeFile | agent.review.Lines
---@return agent.review.Comment
local function comment(path, anchor)
  return { path = path, ft = "lua", text = "why?", anchor = anchor }
end

local FILE = comment("a.lua", { kind = "file" })
local LINE = comment("a.lua", { kind = "lines", lnum = 4, code = { "x" } })
local INTRO = "Notes on your recent changes. Please work through each one.\n"

t.test("a comment is at a file, a line or a range", function ()
  t.eq(format.location(FILE), "a.lua (whole file)")
  t.eq(format.location(LINE), "a.lua:4")
  t.eq(format.location(comment("a.lua", { kind = "lines", lnum = 4, code = { "x", "y" } })), "a.lua:4-5")
  t.eq(format.location(comment("a.lua", { kind = "lines", lnum = 4, code = {} })), "a.lua:4")
end)

for what, case in pairs({
  ["only a message is one page"] = {
    { reviewed = {}, comments = {}, message = "hi" },
    { "# Review comments\n\n## Overview\n\nhi\n\n" .. INTRO }
  },
  ["a message and the intro come before the comments"] = {
    { reviewed = {}, comments = { FILE, LINE }, message = "hi" },
    {
      "# Review comments\n\n## Overview\n\nhi\n\n" .. INTRO,
      "## 1. a.lua (whole file)\n\nwhy?\n",
      "## 2. a.lua:4\n\n```lua\nx\n```\n\nwhy?\n"
    }
  },
  ["without a message the first comment has the intro"] = {
    { reviewed = {}, comments = { FILE, LINE } },
    {
      "# Review comments\n\n" .. INTRO .. "\n## 1. a.lua (whole file)\n\nwhy?\n",
      "## 2. a.lua:4\n\n```lua\nx\n```\n\nwhy?\n"
    }
  }
}) do
  t.test(what, function () t.eq(format.pages(case[1]), case[2]) end)
end

t.test("text wraps between words, keeping its blank lines", function ()
  t.eq(format.wrap("one two three four five\n\n  six", 20), { "one two three four", "five", "", "six" })
  t.eq(format.wrap("a", 1), { "a" })
end)
