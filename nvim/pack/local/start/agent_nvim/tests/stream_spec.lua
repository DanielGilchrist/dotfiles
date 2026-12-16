local t = require("t")
local stream = require("agent.generate.stream")
local words = require("agent.generate.words")

---@param line string
---@return { dest: agent.gen.Dest?, note: string? }
local function header(line)
  local dest, note = stream.header(line)
  return { dest = dest, note = note }
end

t.test("header notes", function ()
  t.eq(header("@@ replace lines 12-12 # use ClockInTime instead of the helper"), {
    dest = { kind = "replace", first = 12, last = 12 },
    note = "use ClockInTime instead of the helper"
  })
  t.eq(header("@@ replace lines 3 of src/a b.lua # why"), {
    dest = { kind = "replace_in", first = 3, last = 3, path = "src/a b.lua" },
    note = "why"
  })
  t.eq(header("@@ new file lib/#odd.lua # add the module"), {
    dest = { kind = "new", path = "lib/#odd.lua" },
    note = "add the module"
  })
  t.eq(header("@@ end of x.lua # keep #1 and # 2"), {
    dest = { kind = "append", path = "x.lua" },
    note = "keep #1 and # 2"
  })
  t.eq(header("@@ after line 4 of f.lua"), { dest = { kind = "after_in", line = 4, path = "f.lua" } })
  t.eq(header("@@ after line 4 # spacing  "), { dest = { kind = "after", line = 4 }, note = "spacing" })
  t.eq(header("@@ cursor #"), { dest = { kind = "here" } })
  t.eq(header("@@ selection # tighten"), { dest = { kind = "here" }, note = "tighten" })
  t.eq(header("@@ replace lines 2-5 #"), { dest = { kind = "replace", first = 2, last = 5 } })
  t.eq(header("@@ somewhere # nope"), {})
end)

t.test("header notes not set off by spaces, or in backticks", function ()
  local three = { kind = "replace", first = 3, last = 3 }
  t.eq(header("@@ replace lines 3-3 #why"), { dest = three, note = "why" })
  t.eq(header("@@ replace lines 3-4#x"), { dest = { kind = "replace", first = 3, last = 4 }, note = "x" })
  t.eq(header("@@ replace lines 3-3 # `why`"), { dest = three, note = "why" })
  t.eq(header("@@ replace lines 3-3 #`why not`"), { dest = three, note = "why not" })
  t.eq(header("@@ end of x.lua#why"), { dest = { kind = "append", path = "x.lua#why" } }, "a path keeps its #")
  t.eq(header("@@ replace lines x#y"), {})
end)

t.test("a path followed by #note keeps the note out of the path", function ()
  t.eq(header("@@ new file src/x.lua #add helper"), { dest = { kind = "new", path = "src/x.lua" }, note = "add helper" })
  t.eq(header("@@ after line 3 of foo.lua #why"), { dest = { kind = "after_in", line = 3, path = "foo.lua" }, note = "why" })
  t.eq(header("@@ end of a.lua #why"), { dest = { kind = "append", path = "a.lua" }, note = "why" })
end)

t.test("format puts the note back", function ()
  local line = stream.format({ kind = "replace_in", first = 1, last = 2, path = "a.lua" }, "cursor", "why not")
  t.eq(line, "@@ replace lines 1-2 of a.lua # why not")
  t.eq(header(line).note, "why not")
  t.eq(stream.format({ kind = "here" }, "selection"), "@@ selection")
end)

t.test("parser hands notes to on_block and keeps them out of the text", function ()
  local blocks, text = {}, {}
  local p = stream.parser({
    strip_fences = true,
    default = { kind = "here" },
    on_block = function (dest, note)
      table.insert(blocks, { dest = dest, note = note })
      return dest
    end,
    on_unreadable = function () end,
    on_text = function (s) table.insert(text, s) end
  })
  local reply = "@@ replace lines 2-2 # rename x\nlocal y = 1\n@@ after line 3 # add\n\nreturn y\n"
  for i = 1, #reply, 3 do p.feed(reply:sub(i, i + 2)) end
  p.finish(true)
  t.eq(blocks, {
    { dest = { kind = "replace", first = 2, last = 2 }, note = "rename x" },
    { dest = { kind = "after", line = 3 }, note = "add" }
  })
  t.eq(table.concat(text), "local y = 1\nreturn y")
end)

---@param reply string
---@return { blocks: table[], text: string, unreadable: string[] }
local function parse(reply)
  local out = { blocks = {}, unreadable = {} }
  local text = {}
  local p = stream.parser({
    strip_fences = true,
    default = { kind = "here" },
    on_block = function (dest, note)
      table.insert(out.blocks, { dest = dest, note = note })
      return dest
    end,
    on_unreadable = function (line) table.insert(out.unreadable, line) end,
    on_text = function (s) table.insert(text, s) end
  })
  for i = 1, #reply, 4 do p.feed(reply:sub(i, i + 3)) end
  p.finish(true)
  out.text = table.concat(text)
  return out
end

t.test("parser drops an unreadable header and the text after it", function ()
  local got = parse("@@ replace lines 1-1 # a\nx\n@@ replace the top # b\ny\n@@ after line 2 # c\nz\n")
  t.eq(got.unreadable, { "@@ replace the top # b" })
  t.eq(#got.blocks, 2)
  t.eq(got.text, "xz")
end)

t.test("parser reads a last header with no newline", function ()
  local got = parse("@@ replace lines 1-1 # a\nx\n@@ replace lines 3-3 # gone")
  t.eq(got.blocks[2], { dest = { kind = "replace", first = 3, last = 3 }, note = "gone" })
  t.eq(got.text, "x")
end)

t.test("word diff pairs lines and finds one changed word", function ()
  local d = words.diff({ "local x = 1", "keep()" }, { "local y = 1", "keep()", "extra()" })
  t.eq(d.old, { { { 6, 7 } } })
  t.eq(d.new, { { { 6, 7 } } })
  t.eq(words.diff({}, { "a" }), { old = {}, new = {} })
end)

t.test("word diff leaves blank lines unpaired", function ()
  t.eq(words.diff({ "", "  " }, { "local b = 2", "x" }), { old = {}, new = {} })
  t.eq(words.diff({ "local b = 2" }, { "" }), { old = {}, new = {} })
end)

t.test("word diff ranges are bytes past a leading tab", function ()
  local d = words.diff({ "\tlocal x = 1" }, { "\tlocal y = 1" })
  t.eq(d.new, { { { 7, 8 } } })
end)
