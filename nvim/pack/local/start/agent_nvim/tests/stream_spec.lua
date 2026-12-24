local t = require("t")
local h = require("helpers")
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

---@class tests.Parsed
---@field blocks     { dest: agent.gen.Dest, note: string?, text: string, closed: boolean }[]
---@field unreadable string[]
---@field stray      string[]

---@return agent.gen.Parser, tests.Parsed
local function parser()
  ---@type tests.Parsed
  local out = { blocks = {}, unreadable = {}, stray = {} }
  local p = stream.parser({
    strip_fences = true,
    default = { kind = "here" },
    on_block = function (dest, note)
      if dest.kind == "after" and dest.line == 99 then return nil end
      local block = { dest = dest, note = note, text = "", closed = false }
      table.insert(out.blocks, block)
      return {
        landed = dest,
        write = function (text)
          t.ok(not block.closed, "text written to a closed block")
          block.text = block.text .. text
          return true
        end,
        close = function ()
          t.ok(not block.closed, "a block closed twice")
          block.closed = true
        end
      }
    end,
    on_unreadable = function (line) table.insert(out.unreadable, line) end,
    on_stray = function (line) table.insert(out.stray, line) end
  })
  return p, out
end

---@param p    agent.gen.Parser
---@param text string
local function feed(p, text)
  for i = 1, #text, 4 do p.feed(text:sub(i, i + 3)) end
end

---@param reply string
---@return tests.Parsed
local function parse(reply)
  local p, out = parser()
  feed(p, reply)
  p.finish(true)
  return out
end

---@param parsed tests.Parsed
---@return string[]
local function texts(parsed)
  return vim.tbl_map(function (b) return b.text end, parsed.blocks)
end

t.test("parser hands notes to on_block and keeps them out of the text", function ()
  t.eq(parse("@@ replace lines 2-2 # rename x\nlocal y = 1\n@@ after line 3 # add\n\nreturn y\n").blocks, {
    { dest = { kind = "replace", first = 2, last = 2 }, note = "rename x", text = "local y = 1", closed = true },
    { dest = { kind = "after", line = 3 }, note = "add", text = "\nreturn y", closed = true }
  })
end)

t.test("parser drops an unreadable header and the text after it", function ()
  local got = parse("@@ replace lines 1-1 # a\nx\n@@ replace the top # b\ny\n@@ after line 2 # c\nz\n")
  t.eq(got.unreadable, { "@@ replace the top # b" })
  t.eq(texts(got), { "x", "z" })
end)

t.test("parser reads a last header with no newline", function ()
  local got = parse("@@ replace lines 1-1 # a\nx\n@@ replace lines 3-3 # gone")
  t.eq(got.blocks[2], { dest = { kind = "replace", first = 3, last = 3 }, note = "gone", text = "", closed = true })
  t.eq(texts(got), { "x", "" })
end)

t.test("parser reads a header after a tool call that cut a line short", function ()
  local p, got = parser()
  feed(p, "@@ after line 1 # a\nfoo()")
  p.interrupt()
  t.eq(got.blocks[1], { dest = { kind = "after", line = 1 }, note = "a", text = "foo()", closed = true })
  feed(p, "@@ after line 2 # b\nbar()\n")
  p.finish(true)
  t.eq(texts(got), { "foo()", "bar()" })
  t.eq({ got.unreadable, got.stray }, { {}, {} })
end)

t.test("parser reads a header a tool call follows with no newline", function ()
  local p, got = parser()
  feed(p, "@@ replace lines 3-3 # gone")
  p.interrupt()
  p.finish(true)
  t.eq(got.blocks, { { dest = { kind = "replace", first = 3, last = 3 }, note = "gone", text = "", closed = true } })
end)

t.test("parser drops text after a tool call that a header or a tool call follows", function ()
  local p, got = parser()
  feed(p, "@@ after line 1 # a\nfoo()\n")
  p.interrupt()
  feed(p, "Now the callers.\n")
  p.interrupt()
  feed(p, "Found them.\nBoth.\n@@ after line 2 # b\nqux()\n")
  p.finish(true)
  t.eq(texts(got), { "foo()", "qux()" })
  t.eq(got.stray, {})
end)

t.test("parser doesn't report text that a tool call ended the reply after", function ()
  local p, got = parser()
  feed(p, "@@ after line 1 # a\nfoo()\n")
  p.interrupt()
  feed(p, "Now the callers.\n")
  p.interrupt()
  p.finish(true)
  t.eq(got.stray, {})
end)

t.test("parser reports the first line of a reply's end with no header", function ()
  for _, header_text in ipairs({ "@@ after line 99 # refused", "@@ replace the top # unreadable", "@@ cursor # a" }) do
    local p, got = parser()
    feed(p, header_text .. "\nfoo()\n")
    p.interrupt()
    feed(p, "\nbar()\nbaz()\n")
    t.eq(got.stray, {}, header_text)
    p.finish(true)
    t.eq(got.stray, { "bar()" }, header_text)
  end
end)

t.test("parser says nothing of text after a tool call when stopped", function ()
  local p, got = parser()
  feed(p, "@@ after line 1 # a\nfoo()\n")
  p.interrupt()
  feed(p, "bar()\nbaz")
  p.finish(false)
  t.eq(got.stray, {})
end)

t.test("parser reads a reply the same however it is split", function ()
  for reply, expected in pairs({
    ["@@ cursor # a\n  \n\t\n  foo()\n"] = "  foo()",
    ["@@ after line 1 # a\n  \nfoo()\n"] = "  \nfoo()",
    ["@@ cursor # a\n  "] = "",
    ["@@ after line 1 # a\n  ```lua\n  foo()\n  ```\n"] = "  foo()",
    ["@@ cursor # a\n```lua\n\n  foo()\n```\n"] = "  foo()",
    ["@@ cursor # a\n  <selection>\nfoo()\n"] = "foo()",
    ["```lua\n  \n  foo()\n```\n"] = "  foo()"
  }) do
    for cut = 1, #reply do
      local p, got = parser()
      p.feed(reply:sub(1, cut))
      p.feed(reply:sub(cut + 1))
      p.finish(true)
      t.eq(texts(got), { expected }, ("%q cut at %d"):format(reply, cut))
    end
  end
end)

t.test("parser reports a last line with no header or newline", function ()
  local p, got = parser()
  feed(p, "@@ after line 1 # a\nfoo()\n")
  p.interrupt()
  feed(p, "bar()")
  p.finish(true)
  t.eq(got.stray, { "bar()" })
end)

t.test("parser drops prose before a tool call", function ()
  local p, got = parser()
  feed(p, "Let me look at")
  p.interrupt()
  feed(p, "@@ cursor # a\nfoo()\n")
  p.finish(true)
  t.eq(texts(got), { "foo()" })
  t.eq(got.stray, {})
end)

t.test("parser drops prose before a tool call from a reply with no header", function ()
  local p, got = parser()
  feed(p, "Let me look at\n")
  p.interrupt()
  feed(p, "foo()\n")
  p.finish(true)
  t.eq(got.blocks, { { dest = { kind = "here" }, text = "foo()", closed = true } })
end)

t.test("parser takes a new message at the start, after a tool call and after prose alone", function ()
  local p, got = parser()
  t.eq(p.new_message(), true)
  feed(p, "Let me lo")
  t.eq(p.new_message(), true)
  feed(p, "@@ after line 1 # a\nfoo()\n")
  p.interrupt()
  t.eq(p.new_message(), true)
  feed(p, "@@ after li")
  t.eq(p.new_message(), true)
  feed(p, "@@ after line 2 # b\nbar()\n")
  p.interrupt()
  p.finish(true)
  t.eq(texts(got), { "foo()", "bar()" })
  t.eq({ got.unreadable, got.stray }, { {}, {} })
end)

t.test("parser writes a reply with no header once when its message starts again", function ()
  local p, got = parser()
  feed(p, "foo()\nba")
  t.eq(p.new_message(), true)
  feed(p, "foo()\nbar()\n")
  p.finish(true)
  t.eq(texts(got), { "foo()\nbar()" })
end)

t.test("parser refuses a new message once the last one had a block", function ()
  for _, reply in ipairs({ "@@ after line 1 # a\nfoo()\n", "@@ after line 99 # refused\nfoo()\n", "@@ replace the top # b\n" }) do
    local p = parser()
    feed(p, reply)
    t.eq(p.new_message(), false, reply)
  end
end)

t.test("parser ignores a header cut short by a stop", function ()
  for _, cut in ipairs({ "@", "@@", "@@ replace lines 3-3" }) do
    local p, got = parser()
    feed(p, "@@ after line 1 # a\nfoo()\n" .. cut)
    p.finish(false)
    t.eq(texts(got), { "foo()" }, cut)
    t.eq(got.unreadable, {})
  end
end)

t.test("parser abandoned mid-block closes it once and writes nothing more", function ()
  local p, got = parser()
  feed(p, "@@ after line 1 # a\nfoo()\n@@ repl")
  p.abandon()
  p.abandon()
  t.eq(got.blocks, { { dest = { kind = "after", line = 1 }, note = "a", text = "foo()", closed = true } })
end)

---@param ev string a Claude API event, as JSON
---@return any
local function streamed(ev)
  return stream.event('{"type":"stream_event","parent_tool_use_id":null,"event":' .. ev .. "}")
end

t.test("stream events", function ()
  t.eq(streamed('{"type":"message_start","message":{"stop_reason":null}}'), { kind = "message" })
  t.eq(streamed('{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}'),
    { kind = "text", text = "hi" })
  t.eq(streamed('{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","name":"Read","input":{}}}'),
    { kind = "tool", index = 1, name = "Read" })
  t.eq(streamed('{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{"}}'),
    { kind = "tool_input", index = 1, json = "{" })
  t.eq(streamed('{"type":"content_block_stop","index":1}'), { kind = "block_stop", index = 1 })
  for _, reason in ipairs({ "end_turn", "tool_use" }) do
    local ev = ('{"type":"message_delta","delta":{"stop_reason":%q,"stop_sequence":null}}'):format(reason)
    t.eq(streamed(ev), { kind = "whole" }, reason)
  end
end)

t.test("lines with nothing to act on, or malformed, are ignored", function ()
  for _, line in ipairs({
    "", "not json", "null", "3", '"x"', "[]", "{}",
    '{"type":"system","subtype":"init"}',
    '{"type":"assistant","message":{"content":[]}}',
    '{"type":"stream_event"}',
    '{"type":"stream_event","event":null}'
  }) do
    t.eq(stream.event(line), nil, line)
  end
  for _, ev in ipairs({
    "{}", '{"type":"ping"}', '{"type":"message_stop"}',
    '{"type":"message_delta"}', '{"type":"message_delta","delta":null}',
    '{"type":"message_delta","delta":{"stop_reason":null}}',
    '{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":""}}',
    '{"type":"content_block_start","index":null,"content_block":{"type":"tool_use","name":"Read"}}',
    '{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
    '{"type":"content_block_start","index":1,"content_block":{"type":"tool_use"}}',
    '{"type":"content_block_start","index":1,"content_block":null}',
    '{"type":"content_block_delta","index":0,"delta":{"type":"text_delta"}}',
    '{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":null}}',
    '{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"x"}}',
    '{"type":"content_block_delta","index":null,"delta":{"type":"input_json_delta","partial_json":"{"}}',
    '{"type":"content_block_delta","index":0}',
    '{"type":"content_block_stop"}'
  }) do
    t.eq(streamed(ev), nil, ev)
  end
end)

---@param fields string
---@return any
local function result(fields)
  return h.must(stream.event('{"type":"result",' .. fields .. "}"), "the result was ignored").result
end

t.test("a message that isn't whole ends the run as a result would", function ()
  for reason, err in pairs({
    max_tokens = "the reply was cut off at the output token limit",
    model_context_window_exceeded = "the reply was cut off at the context window limit",
    refusal = "claude declined to finish the reply"
  }) do
    local failed = { kind = "failed", err = err }
    t.eq(streamed(('{"type":"message_delta","delta":{"stop_reason":%q,"stop_sequence":null}}'):format(reason)),
      { kind = "result", result = failed })
    t.eq(result(('"subtype":"success","is_error":false,"result":"x","stop_reason":%q'):format(reason)), failed)
  end
end)

t.test("results say how the run went", function ()
  t.eq(result('"subtype":"success","is_error":false,"result":"x","stop_reason":"end_turn"'), { kind = "ok" })
  t.eq(result('"subtype":"success","is_error":null,"result":"x","stop_reason":null'), { kind = "ok" })
  t.eq(result('"subtype":"success","is_error":true,"result":"API Error: 529"'), { kind = "failed", err = "API Error: 529" })
  t.eq(result('"subtype":"success","is_error":true,"result":""'), { kind = "failed", err = "claude gave no reason" })
  t.eq(result('"subtype":"error_during_execution","is_error":true,"errors":["boom",null,"bang"]'),
    { kind = "failed", err = "boom\nbang" })
  t.eq(result('"subtype":"error_max_turns","is_error":false,"errors":[]'), { kind = "failed", err = "error_max_turns" })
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
