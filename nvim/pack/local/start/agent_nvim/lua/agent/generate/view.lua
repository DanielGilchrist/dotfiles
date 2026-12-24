local util = require("agent.generate.util")
require("agent.generate.highlights")

---@class AgentGenerateView
local M = {}

local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local SPLIT_MIN_COLUMNS = 160
local TICK_MS = 100
local CR, Q = vim.keycode("<CR>"), "q"
local GLYPH = { ok = "✓", stopped = "■", cancelled = "■", failed = "✗" }
local PROBLEM_MS = 8000
local LINGER = vim.api.nvim_create_namespace("agent_generate_linger")

---@class agent.gen.Step
---@field kind  "ok" | "failed"
---@field label string

--- How a run ended.
---@alias agent.gen.Result agent.gen.Finished | agent.gen.Stopped | agent.gen.Cancelled | agent.gen.Failed

---@class agent.gen.Finished
---@field kind "ok"

---@class agent.gen.Stopped
---@field kind "stopped"

--- The prompt was dismissed or the buffer closed.
---@class agent.gen.Cancelled
---@field kind "cancelled"

---@class agent.gen.Failed
---@field kind "failed"
---@field err  string

---@class agent.gen.Spot
---@field buf   integer
---@field row   integer 0-based
---@field label string

---@class agent.gen.View
---@field ns       integer
---@field origin   { win: integer, buf: integer }
---@field started  number
---@field steps    agent.gen.Step[] for the log
---@field state    { kind: "open", timer: uv.uv_timer_t } | { kind: "closed" }
---@field frame    integer
---@field status?  { buf: integer, id: integer }
---@field float?   integer window id
---@field split?   integer window id
---@field spot     fun(): agent.gen.Spot?
---@field subject? string what the run is for, when the user didn't type it
local View = {}
View.__index = View

---@param win? integer
---@return TypeGuard<integer>
local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

---@type integer? the float left open after its run
local lingering

local function dismiss_lingering()
  local win = lingering
  if not win then return end
  lingering = nil
  vim.on_key(nil, LINGER)
  vim.schedule(function () if valid(win) then vim.api.nvim_win_close(win, true) end end)
end

---@param buf integer
---@param row integer
---@return string
local function title(buf, row)
  return ("%s:%d"):format(util.buf_name(buf), row + 1)
end

---@param view agent.gen.View
---@return string
local function elapsed(view)
  return ("%.1fs"):format(vim.uv.hrtime() / 1e9 - view.started)
end

---@param view   agent.gen.View
---@param status string
---@return string
local function heading(view, status)
  return view.subject and (status .. " · " .. view.subject) or status
end

---@param view agent.gen.View
local function clear_status(view)
  if not view.status then return end
  pcall(vim.api.nvim_buf_del_extmark, view.status.buf, view.ns, view.status.id)
  view.status = nil
end

---@param view agent.gen.View
local function render_status(view)
  if view.state.kind == "closed" then return end
  local spot = view.spot()
  if view.status and (not spot or view.status.buf ~= spot.buf) then clear_status(view) end
  if not spot then return end
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, spot.buf, view.ns, spot.row, 0, {
    id = view.status and view.status.id or nil,
    virt_text = { { (" %s claude %s · %s "):format(SPINNER[view.frame], spot.label, elapsed(view)), "AgentGenerateStatus" } },
    virt_text_pos = "eol"
  })
  if ok then view.status = { buf = spot.buf, id = id } end
end

---@param view agent.gen.View
---@param buf  integer
---@param row  integer
---@return boolean
local function on_screen(view, buf, row)
  local win = view.origin.win
  if buf ~= view.origin.buf or not valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then return false end
  local top, bottom = vim.fn.line("w0", win), vim.fn.line("w$", win)
  return row + 1 >= top and row + 1 <= bottom
end

---@param view agent.gen.View
---@param buf  integer
---@param row  integer
---@return integer
local function open_float(view, buf, row)
  local cfg = {
    relative = "editor",
    anchor = "SE",
    row = vim.o.lines - 2,
    col = vim.o.columns - 1,
    width = math.min(100, math.floor(vim.o.columns * 0.5)),
    height = math.min(20, math.floor(vim.o.lines * 0.4)),
    border = "rounded",
    title = " " .. title(buf, row) .. " ",
    title_pos = "left",
    style = "minimal",
    focusable = true,
    zindex = 45
  }
  if valid(view.float) then
    vim.api.nvim_win_set_config(view.float, cfg)
    vim.api.nvim_win_set_buf(view.float, buf)
    return view.float
  end
  dismiss_lingering()
  local win = vim.api.nvim_open_win(buf, false, cfg)
  vim.wo[win].number = true
  vim.wo[win].cursorline = true
  view.float = win
  return win
end

---@param view agent.gen.View
---@param buf  integer
---@param row  integer
---@return integer
local function open_split(view, buf, row)
  if valid(view.split) then
    vim.api.nvim_win_set_buf(view.split, buf)
    return view.split
  end
  if not valid(view.origin.win) then return open_float(view, buf, row) end
  local win = vim.api.nvim_open_win(buf, false, { split = "right", win = view.origin.win })
  view.split = win
  return win
end

---@param view agent.gen.View
---@param win  integer
---@param row  integer
local function follow(view, win, row)
  if not valid(win) then return end
  local buf = vim.api.nvim_win_get_buf(win)
  local lnum = math.min(row + 1, vim.api.nvim_buf_line_count(buf))
  vim.api.nvim_win_set_cursor(win, { lnum, 0 })
  -- winrestview rather than `normal! zz`: on_key watchers must see no keys from us.
  local height = vim.api.nvim_win_get_height(win)
  vim.api.nvim_win_call(win, function ()
    vim.fn.winrestview({ topline = math.max(1, lnum - math.floor(height / 2)) })
  end)
  if win == view.float then
    vim.api.nvim_win_set_config(win, { title = " " .. title(buf, row) .. " ", title_pos = "left" })
  end
end

---@param view agent.gen.View
---@param buf  integer
---@param row  integer 0-based
local function jump(view, buf, row)
  local win = view.origin.win
  if not valid(win) then win = vim.api.nvim_get_current_win() end
  if vim.api.nvim_win_get_buf(win) ~= buf then vim.api.nvim_win_set_buf(win, buf) end
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { math.min(row + 1, vim.api.nvim_buf_line_count(buf)), 0 })
end

--- The float outlives the job until the user's next key, so the last edit
--- stays readable: <CR> jumps to it, q closes it, any other key closes it
--- and does what it would have. A mapped key is let through untouched.
---@param view   agent.gen.View
---@param win    integer
---@param result agent.gen.Result
local function linger(view, win, result)
  dismiss_lingering()
  local buf = vim.api.nvim_win_get_buf(win)
  local row = vim.api.nvim_win_get_cursor(win)[1] - 1
  vim.api.nvim_win_set_config(win, {
    title = (" %s %s · <CR> jump · q close "):format(GLYPH[result.kind], title(buf, row)),
    title_pos = "left"
  })
  lingering = win
  vim.on_key(function (key, typed)
    if typed == "" then return end
    dismiss_lingering()
    local unmapped_normal = key == typed and vim.api.nvim_get_mode().mode == "n"
    if unmapped_normal and typed == CR then
      vim.schedule(function ()
        if vim.api.nvim_buf_is_valid(buf) then jump(view, buf, row) end
      end)
      return ""
    end
    if unmapped_normal and typed == Q then return "" end
  end, LINGER)
end

---@param opts { ns: integer, origin_win: integer, origin_buf: integer, spot: (fun(): agent.gen.Spot?), subject?: string }
---@return agent.gen.View
function M.new(opts)
  local timer = assert(vim.uv.new_timer())
  local view = setmetatable({
    ns = opts.ns,
    origin = { win = opts.origin_win, buf = opts.origin_buf },
    started = vim.uv.hrtime() / 1e9,
    steps = {},
    state = { kind = "open", timer = timer },
    frame = 1,
    spot = opts.spot,
    subject = opts.subject
  }, View)
  timer:start(0, TICK_MS, vim.schedule_wrap(function ()
    if view.state.kind == "closed" then return end
    view.frame = view.frame % #SPINNER + 1
    render_status(view)
  end))
  return view
end

---@param kind  "ok" | "failed"
---@param label string
function View:push(kind, label)
  if self.state.kind == "closed" then return end
  table.insert(self.steps, { kind = kind, label = label })
end

---@param buf integer
---@param row integer
function View:track(buf, row)
  if self.state.kind == "closed" then return end
  for _, win in ipairs({ self.float, self.split }) do
    if valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      follow(self, win, row)
      return
    end
  end
  if on_screen(self, buf, row) then return end
  local win = (buf ~= self.origin.buf and vim.o.columns >= SPLIT_MIN_COLUMNS)
    and open_split(self, buf, row)
    or open_float(self, buf, row)
  follow(self, win, row)
end

---@param result agent.gen.Result
---@return string
local function status_of(result)
  if result.kind == "failed" then return "claude failed" end
  if result.kind == "ok" then return "claude" end
  return ("claude %s"):format(result.kind)
end

--- A clean run says nothing: its hunks and the statusline show what it did.
--- Refused blocks and a failure are listed, as nothing else shows them.
---@param view   agent.gen.View
---@param result agent.gen.Result
local function report(view, result)
  local lines = {}
  for _, s in ipairs(view.steps) do
    if s.kind == "failed" then table.insert(lines, GLYPH.failed .. " " .. s.label) end
  end
  if result.kind == "failed" then table.insert(lines, GLYPH.failed .. " " .. result.err) end
  if #lines == 0 then return end
  local level = result.kind == "failed" and "error" or "warn"
  Snacks.notify[level](table.concat(lines, "\n"), {
    title = heading(view, ("%s · %s"):format(status_of(result), elapsed(view))),
    timeout = PROBLEM_MS
  })
end

---@param result agent.gen.Result
function View:close(result)
  local state = self.state
  if state.kind == "closed" then return end
  self.state = { kind = "closed" }
  state.timer:stop()
  state.timer:close()
  clear_status(self)
  if valid(self.float) then linger(self, self.float, result) end
  report(self, result)
end

return M
