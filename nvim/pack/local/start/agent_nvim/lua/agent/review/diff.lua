local buf_utils = require("utils.buf")

--- Shows in the buffers of a repository what changed since a revision. Nothing
--- else talks to unified.nvim, which has one of everything, so one comparison
--- is open at a time.
---@class AgentReviewDiff
local M = {}

---@class agent.review.Landing Where the cursor was when the comparison was asked for
---@field buf    integer
---@field win    integer
---@field cursor [integer, integer]

---@class agent.review.Comparison
---@field root     string
---@field rev      string
---@field timers   table<integer, uv.uv_timer_t?> By the buffers that show it
---@field landing? agent.review.Landing

local REPAINT_MS = 300

---@type agent.review.Comparison?
local open

--- The buffers git is asked about, and whether that is out of date by now.
---@type table<integer, "wanted" | "stale" | nil>
local painting = {}

local group = vim.api.nvim_create_augroup("agent_review_diff", { clear = true })

---@param buf integer
local function clear(buf)
  if not vim.api.nvim_buf_is_valid(buf) then return end
  vim.api.nvim_buf_clear_namespace(buf, require("unified.config").ns_id, 0, -1)
  vim.fn.sign_unplace("unified_diff", { buffer = buf })
  require("unified.hunk_store").clear(buf)
  require("unified.virt_scroll").forget(buf)
end

---@param comparison agent.review.Comparison
---@param buf        integer
local function detach(comparison, buf)
  local timer = comparison.timers[buf]
  if not timer then return end
  timer:close()
  comparison.timers[buf] = nil
end

--- Moves the cursor to the first change, unless it was moved meanwhile.
---@param landing agent.review.Landing
local function land(landing)
  local win = landing.win
  if vim.api.nvim_get_current_win() ~= win or vim.api.nvim_win_get_buf(win) ~= landing.buf then return end
  if not vim.deep_equal(vim.api.nvim_win_get_cursor(win), landing.cursor) then return end
  require("unified.navigation").jump_to_first_hunk(win, landing.buf)
end

--- unified paints when git answers, whatever happened meanwhile, so what is on
--- the buffer by then is painted over or cleared.
---@param buf integer
local function paint(buf)
  local comparison = open
  if not (comparison and comparison.timers[buf]) then return end
  if painting[buf] then
    painting[buf] = "stale"
    return
  end
  painting[buf] = "wanted"
  require("unified.utils.async").run(function ()
    local ran, shown = pcall(require("unified.git").show_git_diff_against_commit, comparison.rev, buf)
    local stale = painting[buf] == "stale"
    painting[buf] = nil
    if not (open and open.timers[buf]) then
      clear(buf)
    elseif stale or open ~= comparison then
      paint(buf)
    elseif not (ran and shown) then
      detach(open, buf)
    elseif open.landing and open.landing.buf == buf then
      local landing = open.landing
      open.landing = nil
      land(landing)
    end
  end)
end

--- Shows the comparison in `buf` too, if it holds a file of the repository.
---@param buf integer
function M.attach(buf)
  local comparison = open
  if not comparison or comparison.timers[buf] then return end
  local file = buf_utils.file_path(buf)
  if not (file and vim.fs.relpath(comparison.root, file)) then return end
  comparison.timers[buf] = assert(vim.uv.new_timer())
  paint(buf)
end

--- Compares the current buffer with `rev` and moves to its first change, then
--- those attached.
---@param root string
---@param rev  string
function M.open(root, rev)
  M.close()
  local state = require("unified.state")
  state.set_active(true)
  state.set_commit_base(rev)
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  ---@type agent.review.Comparison
  local comparison = {
    root = root,
    rev = rev,
    timers = {},
    landing = { buf = buf, win = win, cursor = vim.api.nvim_win_get_cursor(win) }
  }
  open = comparison
  vim.api.nvim_create_autocmd({ "TextChanged", "InsertLeave", "BufWritePost", "FileChangedShellPost" }, {
    group = group,
    callback = function (args)
      local timer = comparison.timers[args.buf]
      if timer then timer:start(REPAINT_MS, 0, vim.schedule_wrap(function () paint(args.buf) end)) end
    end
  })
  vim.api.nvim_create_autocmd("BufUnload", {
    group = group,
    callback = function (args) detach(comparison, args.buf) end
  })
  M.attach(buf)
end

---@param rev string
function M.compare_with(rev)
  if not open then return end
  open.rev = rev
  require("unified.state").set_commit_base(rev)
  for buf in pairs(open.timers) do paint(buf) end
end

function M.close()
  local comparison = open
  if not comparison then return end
  open = nil
  vim.api.nvim_clear_autocmds({ group = group })
  for buf in pairs(comparison.timers) do detach(comparison, buf) end
  require("unified.command").reset()
end

function M.next_hunk()
  require("unified.navigation").next_hunk()
end

function M.prev_hunk()
  require("unified.navigation").previous_hunk()
end

return M
