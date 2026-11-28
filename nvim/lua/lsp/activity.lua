local M = {}

local SHOW_AFTER_MS = 80
local REDRAW_INTERVAL_MS = 80
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

---@type table<string, string>
local TRACKED_METHODS = {
  ["textDocument/hover"] = "hover",
  ["textDocument/definition"] = "definition",
  ["textDocument/declaration"] = "declaration",
  ["textDocument/typeDefinition"] = "type definition",
  ["textDocument/implementation"] = "implementation",
  ["textDocument/references"] = "references",
  ["textDocument/rename"] = "rename",
  ["textDocument/prepareRename"] = "rename",
  ["textDocument/codeAction"] = "code action",
  ["textDocument/signatureHelp"] = "signature",
  ["textDocument/formatting"] = "format",
  ["textDocument/rangeFormatting"] = "format",
  ["textDocument/documentSymbol"] = "symbols",
  ["workspace/symbol"] = "symbols",
  ["workspace/executeCommand"] = "command",
  ["textDocument/prepareCallHierarchy"] = "call hierarchy",
  ["callHierarchy/incomingCalls"] = "call hierarchy",
  ["callHierarchy/outgoingCalls"] = "call hierarchy"
}

---@class lsp.activity.Operation
---@field name        string
---@field description string

---@type table<string, integer>
local started_at = {}

---@type table<integer, table<string, lsp.activity.Operation>>
local operations = {}

local timer = assert(vim.uv.new_timer())
local timer_running = false

---@param client_id  integer
---@param request_id integer
---@return string
local function request_key(client_id, request_id)
  return client_id .. ":" .. request_id
end

---@return integer
local function now_ms()
  return math.floor(vim.uv.hrtime() / 1e6)
end

---@class lsp.activity.Pending
---@field label  string
---@field client string

---@return lsp.activity.Pending[]
local function slow_requests()
  local pending = {}
  local now = now_ms()

  for _, client in ipairs(vim.lsp.get_clients()) do
    for request_id, request in pairs(client.requests) do
      local label = TRACKED_METHODS[request.method]
      local started = started_at[request_key(client.id, request_id)]

      if label and request.type == "pending" and started and now - started >= SHOW_AFTER_MS then
        table.insert(pending, { label = label, client = client.name })
      end
    end
  end

  return pending
end

---@return lsp.activity.Operation[]
local function running_operations()
  local running = {}
  for _, by_name in pairs(operations) do
    for _, operation in pairs(by_name) do
      table.insert(running, operation)
    end
  end
  return running
end

---@return boolean
local function busy()
  if not vim.tbl_isempty(running_operations()) then
    return true
  end

  for _, client in ipairs(vim.lsp.get_clients()) do
    for _, request in pairs(client.requests) do
      if TRACKED_METHODS[request.method] and request.type == "pending" then
        return true
      end
    end
  end

  return false
end

local function stop_timer()
  timer:stop()
  timer_running = false
  vim.cmd.redrawstatus()
end

local function tick()
  if busy() then
    vim.cmd.redrawstatus()
  else
    stop_timer()
  end
end

local function ensure_timer()
  if timer_running then return end
  timer_running = true
  timer:start(REDRAW_INTERVAL_MS, REDRAW_INTERVAL_MS, vim.schedule_wrap(tick))
end

--- Statusline text for slow user-facing LSP requests and server operations, or "" when idle
---@return string
function M.status()
  local frame = SPINNER[math.floor(now_ms() / REDRAW_INTERVAL_MS) % #SPINNER + 1]

  local pending = slow_requests()
  if #pending > 0 then
    local first = pending[1]
    local more = #pending > 1 and (" +" .. (#pending - 1)) or ""
    return ("%s %s (%s)%s"):format(frame, first.label, first.client, more)
  end

  local running = running_operations()
  if #running > 0 then
    return ("%s %s"):format(frame, running[1].description)
  end

  return ""
end

--- Handler for Sorbet's `sorbet/showOperation` notification
---@param _err   lsp.ResponseError?
---@param params { operationName: string, description: string, status: "start" | "end" }
---@param ctx    lsp.HandlerContext
function M.sorbet_show_operation(_err, params, ctx)
  local by_name = operations[ctx.client_id] or {}
  operations[ctx.client_id] = by_name

  if params.status == "start" then
    by_name[params.operationName] = { name = params.operationName, description = params.description }
    ensure_timer()
  else
    by_name[params.operationName] = nil
  end

  vim.cmd.redrawstatus()
end

function M.setup()
  local group = vim.api.nvim_create_augroup("LspActivity", {})

  vim.api.nvim_create_autocmd("LspRequest", {
    group = group,
    callback = function (ev)
      local data = ev.data
      local key = request_key(data.client_id, data.request_id)

      if data.request.type == "pending" then
        if not TRACKED_METHODS[data.request.method] then return end
        started_at[key] = now_ms()
        ensure_timer()
      else
        started_at[key] = nil
      end
    end
  })

  vim.api.nvim_create_autocmd("LspDetach", {
    group = group,
    callback = function (ev)
      operations[ev.data.client_id] = nil
    end
  })
end

return M
