local t = require("t")
local h = require("helpers")
local box = require("agent.generate.box")

local A = { "local a = 1", "local x = 1", "local c = 3", "local d = 4", "return a" }
local BORDER = 2

---@param keys string
local function feed(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

---@return agent.gen.Box
local function opened()
  return h.must(box.current(), "no box open")
end

---@param buf integer
---@return { row: integer, lines: integer }[]
local function gaps(buf)
  return vim.tbl_map(function (m)
    return { row = m[2], lines = #(m[4].virt_lines or {}) }
  end, h.extmarks(buf, box.GAP_NS))
end

---@param n integer
---@param fmt? string
---@return string[]
local function numbered(n, fmt)
  local out = {}
  for i = 1, n do out[i] = (fmt or "line %d"):format(i) end
  return out
end

---@param buf integer
---@param row integer 1-based
---@param col? integer
---@return { done: boolean?, text: string? }
local function ask(buf, row, col)
  local got = {}
  vim.api.nvim_win_set_cursor(0, { row, col or 0 })
  box.ask({ win = vim.api.nvim_get_current_win(), buf = buf, row = row - 1, label = "Generate" }, function (text)
    got.done, got.text = true, text
  end)
  -- The box's startinsert would only apply once the event loop runs, so keys are fed with their own `i`.
  vim.cmd.stopinsert()
  return got
end

---@param lines string[]
local function type_lines(lines)
  vim.api.nvim_buf_set_lines(opened().buf, 0, -1, false, lines)
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = opened().buf })
end

---@return vim.api.keyset.win_config
local function float_config()
  return vim.api.nvim_win_get_config(opened().win)
end

---@param win integer
---@return integer
local function textoff(win)
  return h.must(vim.fn.getwininfo(win)[1], "no window " .. win).textoff
end

t.test("an insert target opens the box under the cursor row", function ()
  local a = h.open("a.lua", A)
  h.cursor(2, 3)
  h.start("generate")
  t.eq(gaps(a), { { row = 1, lines = 1 + BORDER } })
  opened():cancel()
  t.eq(gaps(a), {})
end)

t.test("a replace target opens the box under the selection", function ()
  local a = h.open("a.lua", A)
  h.cursor(2)
  vim.api.nvim_feedkeys("Vj", "xn!", false)
  h.start("generate")
  t.eq(gaps(a), { { row = 2, lines = 1 + BORDER } })
  t.eq(float_config().title, { { " Rewrite ", "AgentGeneratePromptBorder" } })
  h.answer("")
  t.eq(gaps(a), {})
end)

t.test("a gap target opens the box under the gap row", function ()
  local a = h.open("a.lua", A)
  h.run("generate", "drop", "@@ replace lines 3-4 # drop c and d\n")
  h.cursor(3)
  h.start("follow_up")
  t.eq(gaps(a), { { row = 2, lines = 1 + BORDER } })
  t.eq(float_config().title, { { " Follow up ", "AgentGeneratePromptBorder" } })
  opened():cancel()
end)

t.test("sending removes the gap and the float", function ()
  local a = h.open("a.lua", A)
  local got = ask(a, 2)
  local sent = opened()
  type_lines({ "do it" })
  sent:submit()
  t.eq(got.text, "do it")
  t.eq(gaps(a), {})
  t.ok(not vim.api.nvim_win_is_valid(sent.win), "float left open")
  t.ok(not vim.api.nvim_buf_is_valid(sent.buf), "box buffer left behind")
end)

t.test("the bordered float sits on the gap from the anchor's indent, within the text area", function ()
  local a = h.open("a.lua", { "local a = 1", "if a then", "    local x = 1", "end" })
  vim.wo.number = true
  local origin = vim.api.nvim_get_current_win()
  ask(a, 3)
  local cfg = float_config()
  local text_width = vim.api.nvim_win_get_width(origin) - textoff(origin)
  t.eq({ cfg.relative, cfg.win, cfg.row, cfg.col, cfg.width, cfg.height },
    { "win", origin, 3, textoff(origin) + 4, math.min(80, text_width - 4) - BORDER, 1 })
  t.eq(cfg.border, { "╭", "─", "╮", "│", "╯", "─", "╰", "│" })
  t.eq(cfg.title, { { " Generate ", "AgentGeneratePromptBorder" } })
  t.eq(vim.api.nvim_get_current_win(), opened().win)
end)

t.test("a narrow text area keeps the box wide enough to type in", function ()
  local a = h.open("a.lua", { "local a = 1", string.rep(" ", 30) .. "local x = 1" })
  vim.wo.number = false
  vim.cmd("vsplit | vertical resize 50")
  ask(a, 2)
  local cfg = float_config()
  t.eq({ cfg.col, cfg.width }, { 10, 40 - BORDER })
end)

t.test("the footer names the keys and stays while typing", function ()
  local a = h.open("a.lua", A)
  ask(a, 2)
  local hint = { { " ⏎ send · ⇧⏎ newline · ⎋⎋ cancel ", "AgentGenerateHint" } }
  t.eq(float_config().footer, hint)
  type_lines({ "typed" })
  t.eq(float_config().footer, hint)
  t.eq(vim.api.nvim_buf_get_lines(opened().buf, 0, -1, false), { "typed" }, "the padding isn't in the text")
end)

t.test("the box and the gap grow together up to a limit", function ()
  local a = h.open("a.lua", A)
  ask(a, 1)
  type_lines({ "one", "two", "three" })
  t.eq(vim.api.nvim_win_get_height(opened().win), 3)
  t.eq(gaps(a), { { row = 0, lines = 3 + BORDER } })
  type_lines(numbered(12))
  t.eq(vim.api.nvim_win_get_height(opened().win), 8)
  t.eq(gaps(a), { { row = 0, lines = 8 + BORDER } })
  type_lines({ "" })
  t.eq(vim.api.nvim_win_get_height(opened().win), 1)
  t.eq(gaps(a), { { row = 0, lines = 1 + BORDER } })
end)

t.test("<CR> sends and <S-CR> and <C-j> add lines", function ()
  local a = h.open("a.lua", A)
  local got = ask(a, 2)
  feed("ifirst<S-CR>second<C-j>third")
  t.eq(vim.api.nvim_buf_get_lines(opened().buf, 0, -1, false), { "first", "second", "third" })
  feed("A<CR>")
  h.flush()
  t.eq(got, { done = true, text = "first\nsecond\nthird" })
end)

t.test("<CR> accepts a visible blink.cmp completion instead of sending", function ()
  local a = h.open("a.lua", A)
  local accepted = 0
  local stub = { visible = true }
  function stub.is_visible() return stub.visible end
  function stub.accept()
    accepted = accepted + 1
    return true
  end
  h.replace(package.loaded, "blink.cmp", stub)
  local got = ask(a, 2)
  feed("iword<CR>")
  h.flush()
  t.eq({ accepted, got.done, box.current() ~= nil }, { 1, nil, true })
  stub.visible = false
  feed("A<CR>")
  h.flush()
  t.eq({ accepted, got }, { 1, { done = true, text = "word" } })
end)

t.test("cancelling puts focus and the cursor back", function ()
  for _, keys in ipairs({ "iabc<Esc><Esc>", "iabc<C-c>", "iabc<Esc>q", "iabc<Esc><Cmd>q<CR>" }) do
    local a = h.open("a.lua", A)
    local origin = vim.api.nvim_get_current_win()
    local got = ask(a, 3, 4)
    feed(keys)
    h.flush()
    t.eq({ got, gaps(a), box.current() }, { { done = true }, {}, nil }, keys)
    t.eq({ vim.api.nvim_get_current_win(), vim.api.nvim_win_get_cursor(origin), vim.api.nvim_get_mode().mode },
      { origin, { 3, 4 }, "n" }, keys)
  end
end)

t.test("one <Esc> leaves insert mode and keeps the box", function ()
  local a = h.open("a.lua", A)
  ask(a, 2)
  feed("ityped<Esc>")
  t.ok(box.current() ~= nil, "one <Esc> closed the box")
end)

t.test("sending blank text cancels", function ()
  local a = h.open("a.lua", A)
  local got = ask(a, 2)
  feed("i   <CR>")
  h.flush()
  t.eq(got, { done = true })
  t.eq(gaps(a), {})
end)

t.test("up and down recall earlier asks and bring the draft back", function ()
  local a = h.open("a.lua", A)
  for _, text in ipairs({ "older ask", "newer ask", "older ask" }) do
    ask(a, 2)
    type_lines({ text })
    opened():submit()
  end
  ask(a, 2)
  local function shown() return vim.api.nvim_buf_get_lines(opened().buf, 0, -1, false) end
  feed("imy draft<Esc>")
  feed("<Up>")
  t.eq(shown(), { "older ask" }, "most recent first")
  feed("<Up>")
  t.eq(shown(), { "newer ask" }, "duplicates are dropped")
  feed("<Down>")
  t.eq(shown(), { "older ask" })
  feed("<Down>")
  t.eq(shown(), { "my draft" })
  feed("<Down>")
  t.eq(shown(), { "my draft" }, "nothing newer than the draft")
end)

t.test("up and down walk a wrapped line by screen row before recalling", function ()
  local a = h.open("a.lua", A)
  ask(a, 2)
  type_lines({ "earlier" })
  opened():submit()
  ask(a, 2)
  local long = vim.trim(string.rep("word ", 40))
  type_lines({ long })
  local float = opened().win
  t.ok(vim.api.nvim_win_text_height(float, {}).all >= 3, "the line doesn't wrap")
  vim.api.nvim_win_set_cursor(float, { 1, #long - 1 })
  local function screen_row() return vim.api.nvim_win_call(float, vim.fn.winline) end
  local last = screen_row()
  feed("<Up>")
  t.eq({ screen_row(), vim.api.nvim_buf_get_lines(opened().buf, 0, -1, false) }, { last - 1, { long } })
  feed("<Down>")
  t.eq(screen_row(), last)
  feed("gg0<Up>")
  t.eq(vim.api.nvim_buf_get_lines(opened().buf, 0, -1, false), { "earlier" })
end)

t.test("leaving the box cancels it", function ()
  local a = h.open("a.lua", A)
  vim.cmd("split")
  local origin = vim.api.nvim_get_current_win()
  local got = ask(a, 2, 2)
  vim.cmd("wincmd j")
  h.flush()
  t.eq(got, { done = true })
  t.eq(gaps(a), {})
  t.eq(vim.api.nvim_get_current_win(), origin)
  t.eq(vim.api.nvim_win_get_cursor(origin), { 2, 2 })
end)

for what, first in pairs({ ["the last line"] = 4, ["every line"] = 0 }) do
  t.test("the box outlives " .. what .. " being deleted under it", function ()
    local a = h.open("a.lua", A)
    ask(a, 5)
    vim.api.nvim_buf_set_lines(a, first, -1, false, {})
    type_lines({ "one", "two" })
    t.eq({ #gaps(a), float_config().hide }, { 1, false })
  end)
end

t.test("closing the origin window cancels it", function ()
  local a = h.open("a.lua", A)
  vim.cmd("split")
  local origin = vim.api.nvim_get_current_win()
  local got = ask(a, 2)
  vim.api.nvim_win_close(origin, true)
  h.flush()
  t.eq(got, { done = true })
  t.eq(box.current(), nil)
end)

t.test("starting while a box is open is refused and keeps the box", function ()
  local a = h.open("a.lua", A)
  h.cursor(2)
  h.start("generate")
  local first = opened()
  vim.cmd.stopinsert()
  h.start("generate")
  t.eq(opened(), first)
  t.ok(vim.api.nvim_win_is_valid(first.win), "the first float closed")
  t.eq(h.notified, { { level = "warn", msg = "finish or cancel the open prompt first" } })
  t.eq(gaps(a), { { row = 1, lines = 1 + BORDER } })
end)

t.test("claude ending while the box asks closes it and keeps what was typed", function ()
  local a = h.open("a.lua", A)
  h.cursor(2)
  h.start("generate")
  type_lines({ "half an ask" })
  h.exit(1, "boom")
  h.flush()
  t.eq({ box.current(), gaps(a) }, { nil, {} })
  t.eq(h.notified, { {
    level = "error",
    msg = "claude stopped before the prompt was sent: claude exited 1: boom. ↑ in the next prompt brings back what you typed"
  } })
  ask(a, 2)
  feed("<Up>")
  t.eq(vim.api.nvim_buf_get_lines(opened().buf, 0, -1, false), { "half an ask" })
end)

t.test("a box opened at the window's bottom scrolls it into view", function ()
  local a = h.open("many.lua", numbered(100))
  local origin = vim.api.nvim_get_current_win()
  ask(a, vim.fn.line("w$"))
  type_lines({ "one", "two", "three" })
  t.ok(vim.fn.line("w0", origin) > 1, "the window didn't scroll")
  t.eq(vim.api.nvim_win_get_height(opened().win), 3)
  t.eq(float_config().hide, false)
end)

---@param win integer
---@param topline integer
local function scroll_to(win, topline)
  vim.api.nvim_win_call(win, function () vim.fn.winrestview({ topline = topline }) end)
  vim.api.nvim_exec_autocmds("WinScrolled", { pattern = tostring(win) })
end

t.test("the box hides while its anchor is scrolled out and shows when it's back", function ()
  local a = h.open("many.lua", numbered(100))
  local origin = vim.api.nvim_get_current_win()
  ask(a, 5)
  scroll_to(origin, 20)
  t.eq(float_config().hide, true, "shown above the window")
  scroll_to(origin, 3)
  t.eq({ float_config().hide, float_config().row }, { false, 3 })
end)

t.test("typing while the anchor is scrolled out scrolls it back", function ()
  for _, top in ipairs({ 40, 1 }) do
    local a = h.open("many.lua", numbered(100))
    local origin = vim.api.nvim_get_current_win()
    vim.api.nvim_win_call(origin, function () vim.fn.winrestview({ topline = 20 }) end)
    ask(a, 25)
    scroll_to(origin, top)
    t.eq(float_config().hide, true, "shown with the anchor out of view")
    type_lines({ "typed" })
    t.ok(vim.fn.line("w0", origin) <= 25 and vim.fn.line("w$", origin) >= 25, "anchor still out of view from " .. top)
    t.eq(float_config().hide, false, "box hidden from " .. top)
    opened():cancel()
    h.flush()
  end
end)

t.test("a closed fold at the anchor is opened", function ()
  local a = h.open("many.lua", numbered(20))
  local origin = vim.api.nvim_get_current_win()
  vim.wo.foldmethod = "manual"
  vim.cmd("8,10fold")
  ask(a, 9)
  t.eq(vim.fn.foldclosed(9), -1)
  t.eq(gaps(a), { { row = 8, lines = 1 + BORDER } })
  local below = vim.api.nvim_win_text_height(origin, { start_row = 0, end_row = 8 }).all
  t.eq(float_config().row, below)
end)

t.test("with nowrap and a scrolled view the box starts at the text area and leaves the anchor line", function ()
  local a = h.open("many.lua", numbered(40, "local value_%d = compute(1)"))
  local origin = vim.api.nvim_get_current_win()
  vim.wo.number = true
  vim.wo.wrap = false
  vim.api.nvim_win_set_cursor(origin, { 6, 0 })
  vim.cmd("normal! 5zl")
  ask(a, 6)
  local cfg = float_config()
  t.eq({ cfg.col, cfg.row, cfg.hide }, { textoff(origin), 6, false })
end)

t.test("the gap shows only in the box's window", function ()
  local a = h.open("a.lua", A)
  vim.cmd("vsplit")
  local origin = vim.api.nvim_get_current_win()
  local other = vim.fn.win_getid(vim.fn.winnr("l"))
  ask(a, 2)
  t.eq(vim.api.nvim__ns_get(box.GAP_NS).wins, { origin })
  t.eq(vim.api.nvim_win_text_height(other, { start_row = 0, end_row = 2 }).all, 3)
  t.eq(vim.api.nvim_win_text_height(origin, { start_row = 0, end_row = 2 }).all, 3 + 1 + BORDER)
end)

t.test("the box follows the origin's text area when its columns change", function ()
  local a = h.open("a.lua", A)
  local origin = vim.api.nvim_get_current_win()
  ask(a, 2)
  vim.wo[origin].signcolumn = "yes:2"
  t.eq(float_config().col, textoff(origin))
  t.eq(float_config().width, vim.api.nvim_win_get_width(origin) - textoff(origin) - BORDER)
end)

t.test("a narrow box drops hints from the end of the footer, keeping send", function ()
  local a = h.open("a.lua", A)
  vim.wo.number = false
  vim.cmd("vsplit | vertical resize 22")
  ask(a, 2)
  local cfg = float_config()
  local text = cfg.footer[1][1]
  t.ok(vim.startswith(text, " ⏎ send"), "footer should start with send: " .. vim.inspect(text))
  t.ok(vim.api.nvim_strwidth(text) <= cfg.width, "footer wider than the box")
end)

t.test("the box follows its gap when lines are added above it from elsewhere", function ()
  local a = h.open("a.lua", A)
  ask(a, 3)
  local before = h.must(float_config().row, "the box has no row")
  vim.api.nvim_buf_set_lines(a, 0, 0, false, { "-- one", "-- two", "-- three" })
  vim.wait(100, function () return float_config().row ~= before end, 10)
  t.eq(float_config().row, before + 3)
  t.eq(gaps(a), { { row = 5, lines = 1 + BORDER } })
end)
