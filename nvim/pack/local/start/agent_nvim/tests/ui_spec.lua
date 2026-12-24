local t = require("t")
local h = require("helpers")
local at = require("attached")
local fake_agent = require("fake_agent")
local ui = require("agent.ui")

---@return table<string, tests.agent.Answer>
local function nobody()
  return {}
end

---@return table<string, tests.agent.Answer>
local function here()
  return at.running({ fix = vim.fn.getcwd() })
end

---@param keys string
local function press(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "xt", false)
end

--- Opens a prompt over a file and returns what happened to it, oldest first.
---@param opts agent.PromptOpts
---@return string[] log
---@return integer code The buffer it was opened over
local function prompt(opts)
  local code = h.open("code.txt", { "code" })
  ---@type string[]
  local log = {}
  opts.on_close = function () table.insert(log, "closed") end
  ui.new_prompt(function (text) table.insert(log, "submitted " .. text) end, opts)
  vim.cmd.stopinsert()
  return log, code
end

---@param buf integer
---@return boolean
local function is_prompt(buf)
  return vim.bo[buf].filetype == "markdown"
end

---@return integer
local function prompts()
  return #vim.tbl_filter(is_prompt, vim.api.nvim_list_bufs())
end

---@type table<string, { split: boolean }>
local PLACES = { ["a split"] = { split = true }, ["a float"] = { split = false } }

local CLOSING = {
  ["q"] = "ihi<Esc>q",
  ["<C-c>"] = "ihi<C-c>",
  ["<C-c> in normal mode"] = "ihi<Esc><C-c>",
  ["<Esc><Esc>"] = "ihi<Esc><Esc><Esc>",
  [":q"] = "ihi<Esc>:q<CR>",
  ["<C-w>c"] = "ihi<Esc><C-w>c",
  [":bdelete"] = "ihi<Esc>:bdelete<CR>",
  [":x"] = "ihi<Esc>:x<CR>",
  [":enew"] = "ihi<Esc>:enew<CR>",
  [":only from the code"] = "ihi<Esc><C-w>p:only<CR>",
  [":tabonly from another tab"] = "ihi<Esc>:tabnew<CR>:tabonly<CR>"
}

for place, where in pairs(PLACES) do
  for how, keys in pairs(CLOSING) do
    at.test("a prompt in " .. place .. " closed with " .. how .. " says so once", nobody, function ()
      local log = prompt({ split = where.split })
      press(keys)
      t.eq(log, { "closed" })
      t.eq(prompts(), 0)
    end)
  end

  at.test("a prompt in " .. place .. " closes before its text is submitted", nobody, function ()
    local log = prompt({ split = where.split })
    press("i  hi <C-s>")
    t.eq(log, { "closed", "submitted hi" })
    t.eq(prompts(), 0)
  end)

  at.test("an empty prompt in " .. place .. " is submitted only when that is allowed", nobody, function ()
    local log = prompt({ split = where.split })
    press("i <C-s>")
    t.eq(log, { "closed" })
    log = prompt({ split = where.split, initial = "old", allow_empty = true })
    press("dd<C-s>")
    t.eq(log, { "closed", "submitted " })
  end)

  for how, keys in pairs({ ["submitting"] = "ihi<C-s>", ["cancelling"] = "ihi<C-c>" }) do
    at.test(how .. " a prompt in " .. place .. " while typing leaves insert mode", nobody, function ()
      local _, code = prompt({ split = where.split })
      press(keys .. "0")
      t.eq(vim.api.nvim_get_current_buf(), code)
      t.eq(h.lines(code), { "code" })
    end)
  end
end

at.test("a prompt left in the only window can be submitted", nobody, function ()
  local log, code = prompt({ split = true })
  press("ihi<Esc>:only<CR><C-s>")
  t.eq(log, { "closed", "submitted hi" })
  t.eq(vim.api.nvim_get_current_buf(), code)
end)

at.test("a prompt shown twice closes in both windows", nobody, function ()
  local log = prompt({ split = true })
  press("ihi<Esc>:split<CR><C-s>")
  t.eq(log, { "closed", "submitted hi" })
  t.eq(#vim.api.nvim_list_wins(), 1)
end)

at.test("the composer and a prompt open the same window", nobody, function ()
  ---@return table<string, any>
  local function window()
    local wo = vim.wo
    return {
      height = vim.api.nvim_win_get_height(0),
      wrap = wo.wrap,
      linebreak = wo.linebreak,
      number = wo.number,
      relativenumber = wo.relativenumber
    }
  end
  h.replace(vim.o, "number", true)
  prompt({ split = true })
  local expected = window()
  press("q")
  vim.wo.wrap = false
  vim.wo.number = true
  vim.wo.relativenumber = true
  require("agent.composer").show()
  t.eq(window(), expected)
  t.eq(expected, { height = 10, wrap = true, linebreak = true, number = false, relativenumber = false })
end)

t.test("a prompt's title is shown as it is, not run", function ()
  vim.g.ran = nil
  local title = " review: %{execute('let g:ran = 1')}%#Error#50%.lua "
  ui.new_prompt(function () end, { split = true, title = title })
  local shown = vim.api.nvim_eval_statusline(vim.wo.winbar, { use_winbar = true, maxwidth = 200 })
  vim.cmd("bwipeout!")
  t.eq({ shown.str, vim.g.ran }, { title })
end)

t.test("a folder's name in the terminal title is shown as it is, not run", function ()
  vim.g.ran = nil
  local name, titlestring = "nvim %{execute('let g:ran = 1')}", vim.o.titlestring
  local tabs = require("config.tabs")
  h.replace(tabs, "title", function () return name end)
  tabs.refresh_title()
  local shown = vim.api.nvim_eval_statusline(vim.o.titlestring, {})
  vim.o.titlestring = titlestring
  t.eq({ shown.str, vim.g.ran }, { name })
end)

at.test("sending from the composer while typing leaves insert mode", here, function (a)
  local code = h.open("code.txt", { "code" })
  at.attach(a, "fix")
  vim.fn.win_gotoid(h.must(vim.fn.win_findbuf(code)[1], "the code isn't shown"))
  a.cli.answers["prompt fix -- hi"] = {}
  require("agent.composer").show()
  local composer = vim.api.nvim_get_current_buf()
  local left = false
  vim.api.nvim_create_autocmd("InsertLeave", {
    buffer = composer,
    callback = function () left = vim.bo[composer].modifiable end
  })
  press("ihi<C-s>")
  t.ok(left, "still in insert mode when the text was sent")
  at.eventually("the composer stayed", function () return #vim.fn.win_findbuf(composer) == 0 end)
  t.eq(fake_agent.lines(a.cli)[#a.cli.calls], "prompt fix -- hi")
end)

at.test("a selection in a file is referred to by its path", nobody, function (a)
  local buf = h.open("code.txt", { "one", "two", "three" })
  h.select(2, 3)
  a.agent.send_visual()
  t.eq(h.lines(0), { ("@%s:2-3"):format(vim.uv.fs_realpath(vim.api.nvim_buf_get_name(buf))), "" })
end)

---@type table<string, fun(buf: integer)>
local NOT_FILES = {
  ["a named scratch buffer"] = function (buf)
    vim.bo[buf].buftype = "nofile"
    vim.api.nvim_buf_set_name(buf, "agent-scrollback://fix")
  end,
  ["an unnamed buffer"] = function () end
}
for what, make in pairs(NOT_FILES) do
  at.test("a selection in " .. what .. " refers to nothing", nobody, function (a)
    vim.cmd.enew()
    make(vim.api.nvim_get_current_buf())
    h.select(1, 1)
    a.agent.send_visual()
    t.eq(at.messages(), { "warn: this buffer isn't a file the agent can read" })
    t.eq(#vim.api.nvim_list_wins(), 1)
  end)
end

at.test("a selection in a help page refers to its file", nobody, function (a)
  vim.cmd("help map.txt")
  local page = h.must(vim.uv.fs_realpath(vim.api.nvim_buf_get_name(0)), "no help page")
  h.select(1, 2)
  a.agent.send_visual()
  t.ok(table.concat(h.lines(0), "\n"):find("@" .. page .. ":1-2", 1, true) ~= nil, "no reference")
end)

at.test("a selection in a symlinked file refers to the file", nobody, function (a)
  local real = vim.fs.joinpath(at.directory("wt"), "code.txt")
  vim.fn.writefile({ "x" }, real)
  vim.uv.fs_symlink(real, real .. ".link")
  vim.cmd.edit(real .. ".link")
  h.select(1, 1)
  a.agent.send_visual()
  t.ok(table.concat(h.lines(0), "\n"):find("@" .. h.must(vim.uv.fs_realpath(real), "no file") .. ":1", 1, true) ~= nil, "no reference")
end)

at.test("the prompt of an agent that couldn't start is there for the next try", nobody, function (a)
  h.replace(ui, "agent_name", function (_, on_confirm) on_confirm("fix") end)
  a.agent.new_agent()
  press("ione<CR>two<C-s>")
  at.told("info: the prompt is kept, <leader>an opens it again")
  a.agent.new_agent()
  t.eq(h.lines(0), { "one", "two" })
  press("<Esc>q")
  a.agent.new_agent()
  t.eq(h.lines(0), { "" })
  press("<Esc>q")
end)

at.test("a prompt closed from inside an autocommand says so", nobody, function ()
  local closed = 0
  ui.new_prompt(function () end, { split = true, on_close = function () closed = closed + 1 end })
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_create_autocmd("BufEnter", {
    once = true,
    callback = function () vim.api.nvim_buf_delete(buf, { force = true }) end
  })
  vim.cmd("wincmd p")
  t.eq(closed, 1)
end)

at.test("a new agent gets its prompt as typed, dashes and lines included", nobody, function (a)
  h.replace(ui, "agent_name", function (_, on_confirm) on_confirm("fix") end)
  a.agent.new_agent()
  press("i- one<CR>--two<C-s>")
  t.eq(fake_agent.lines(a.cli), { "attach fix --prompt=- one\n--two --headless" })
end)

at.test("an agent can be called agents", nobody, function ()
  ---@type string?
  local named
  h.replace(Snacks, "input", function (_, on_confirm)
    on_confirm("agents")
    return { on = function () end }
  end)
  ui.agent_name("agent name", function (name) named = name end)
  t.eq(named, "agents")
end)

at.test("<C-S-x> reads the scrollback from an agent's terminal and is free in others", here, function (a)
  require("agent.keymaps").register()
  at.attach(a, "fix")
  a.cli.answers["dump fix --scrollback --plain"] = { out = "said\n" }
  t.eq(vim.fn.maparg("<C-S-x>", "t"), "")
  vim.fn.win_gotoid(h.must(vim.fn.win_findbuf(h.must(at.terminal_of("fix"), "no terminal"))[1], "the terminal isn't shown"))
  vim.fn.maparg("<C-S-x>", "t", false, true).callback()
  at.eventually("no scrollback opened", function ()
    return vim.api.nvim_buf_get_name(0):match("agent%-scrollback://fix$") ~= nil
  end)
  t.eq(h.lines(0), { "said" })
end)
