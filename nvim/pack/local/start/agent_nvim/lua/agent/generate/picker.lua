local hunks = require("agent.generate.hunks")
local util = require("agent.generate.util")
require("agent.generate.highlights")
local notify = require("utils.notify").with_title("agent")

--- Every pending hunk across buffers, with its diff as the preview.
---@class AgentGeneratePicker
local M = {}

---@param p agent.gen.PendingPlaced
---@return string[]
local function current_lines(p)
  if p.hunk.kind == "lines" then return vim.api.nvim_buf_get_lines(p.hunk.buf, p.first, p.stop, false) end
  return {}
end

---@param p       agent.gen.PendingPlaced
---@param current string[]
---@return string
local function diff(p, current)
  local h = p.hunk
  local out = {
    ("@@ -%d,%d +%d,%d @@ %s"):format(p.top + 1, #h.original, p.top + 1, #current, util.buf_name(h.buf))
  }
  for _, line in ipairs(h.original) do table.insert(out, "-" .. line) end
  for _, line in ipairs(current) do table.insert(out, "+" .. line) end
  return table.concat(out, "\n")
end

---@class agent.gen.HunkItem : snacks.picker.finder.Item
---@field name    string
---@field note    string
---@field added   integer
---@field removed integer
---@field pos     snacks.picker.Pos
---@field hunk    agent.gen.PendingHunk

---@param p agent.gen.PendingPlaced
---@return agent.gen.HunkItem
local function item(p)
  local h = p.hunk
  local current = current_lines(p)
  local name = util.buf_name(h.buf)
  local note = util.notes(h.notes)
  return {
    text = ("%s:%d %s %s"):format(name, p.top + 1, note, table.concat(current, " ")),
    name = name,
    note = note,
    added = #current,
    removed = #h.original,
    buf = h.buf,
    file = vim.api.nvim_buf_get_name(h.buf),
    pos = { p.top + 1, 0 },
    hunk = h,
    preview = { text = diff(p, current), ft = "diff", loc = false }
  }
end

---@param it agent.gen.HunkItem
---@return snacks.picker.Highlight[]
local function format(it)
  local out = { { it.name, "SnacksPickerFile" }, { ":" .. it.pos[1], "SnacksPickerRow" } }
  if it.added > 0 then table.insert(out, { " +" .. it.added, "Added" }) end
  if it.removed > 0 then table.insert(out, { " -" .. it.removed, "Removed" }) end
  if it.note ~= "" then table.insert(out, { " " .. it.note, "AgentGenerateNote" }) end
  return out
end

---@param picker snacks.Picker
local function after_resolving(picker)
  if #hunks.all() == 0 then
    picker:close()
    notify.info("no pending hunks left")
    return
  end
  picker:find({ refresh = true })
end

---@param resolve fun(h: agent.gen.Hunk)
---@return fun(picker: snacks.Picker)
local function act(resolve)
  return function (picker)
    for _, it in ipairs(picker:selected({ fallback = true })) do resolve(it.hunk) end
    after_resolving(picker)
  end
end

---@param resolve fun()
---@return fun(picker: snacks.Picker)
local function everything(resolve)
  return function (picker)
    resolve()
    after_resolving(picker)
  end
end

function M.open()
  if #hunks.all() == 0 then
    notify.info("no pending hunks")
    return
  end
  Snacks.picker.pick({
    source = "agent_generate_hunks",
    title = "pending hunks",
    finder = function () return vim.tbl_map(item, hunks.all()) end,
    format = format,
    preview = "preview",
    actions = {
      accept_hunk = act(hunks.accept_hunk),
      decline_hunk = act(hunks.decline_hunk),
      accept_all = everything(hunks.accept_all),
      decline_all = everything(hunks.decline_all)
    },
    win = {
      input = {
        keys = {
          ["<c-y>"] = { "accept_hunk", mode = { "n", "i" }, desc = "accept hunk" },
          ["<c-x>"] = { "decline_hunk", mode = { "n", "i" }, desc = "decline hunk" },
          ["<a-y>"] = { "accept_all", mode = { "n", "i" }, desc = "accept all" },
          ["<a-x>"] = { "decline_all", mode = { "n", "i" }, desc = "decline all" }
        }
      },
      list = {
        keys = {
          ["<c-y>"] = { "accept_hunk", desc = "accept hunk" },
          ["<c-x>"] = { "decline_hunk", desc = "decline hunk" },
          ["<a-y>"] = { "accept_all", desc = "accept all" },
          ["<a-x>"] = { "decline_all", desc = "decline all" }
        }
      }
    }
  })
end

return M
