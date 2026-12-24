local t = require("t")
local format = require("agent.review.format")

---@param anchor agent.review.WholeFile | agent.review.Lines
---@param place  agent.review.Place
---@return agent.review.Located
local function comment(anchor, place)
  return { comment = { path = "a.lua", ft = "lua", text = "why?", anchor = anchor }, place = place }
end

local FILE = comment({ kind = "file" }, { kind = "file", lnum = 1, last = 1 })
local LINE = comment({ kind = "lines", lnum = 9, code = { "x" } }, { kind = "found", lnum = 4, last = 4 })
local INTRO = "Notes on your recent changes. Please work through each one.\n"

t.test("a comment is at a file, a line or a range", function ()
  t.eq(format.location("a.lua", FILE.place), "a.lua (whole file)")
  t.eq(format.location("a.lua", LINE.place), "a.lua:4")
  t.eq(format.location("a.lua", { kind = "found", lnum = 4, last = 5 }), "a.lua:4-5")
  t.eq(format.location("a.lua", { kind = "outdated", lnum = 4, last = 5 }), "a.lua:4-5 (outdated)")
end)

for what, case in pairs({
  ["only a message is one page"] = {
    {},
    { "# Review comments\n\n## Overview\n\nhi\n\n" .. INTRO },
    message = "hi"
  },
  ["a message and the intro come before the comments"] = {
    { FILE, LINE },
    {
      "# Review comments\n\n## Overview\n\nhi\n\n" .. INTRO,
      "## 1. a.lua (whole file)\n\nwhy?\n",
      "## 2. a.lua:4\n\n```lua\nx\n```\n\nwhy?\n"
    },
    message = "hi"
  },
  ["without a message the first comment has the intro"] = {
    { FILE, LINE },
    {
      "# Review comments\n\n" .. INTRO .. "\n## 1. a.lua (whole file)\n\nwhy?\n",
      "## 2. a.lua:4\n\n```lua\nx\n```\n\nwhy?\n"
    }
  }
}) do
  t.test(what, function () t.eq(format.pages(case[1], case.message), case[2]) end)
end

t.test("a comment whose code is gone says so, with the code it was about", function ()
  t.eq(format.pages({ { comment = LINE.comment, place = { kind = "outdated", lnum = 4, last = 5 } } }), {
    "# Review comments\n\n" .. INTRO .. "\n## 1. a.lua:4-5 (outdated)\n\n"
      .. "This code has changed or is gone since the comment, so its line number is a guess. It was:\n\n```lua\nx\n```\n\nwhy?\n"
  })
end)

t.test("text wraps between words, keeping its blank lines", function ()
  t.eq(format.wrap("one two three four five\n\n  six", 20), { "one two three four", "five", "", "six" })
  t.eq(format.wrap("a", 1), { "a" })
end)
