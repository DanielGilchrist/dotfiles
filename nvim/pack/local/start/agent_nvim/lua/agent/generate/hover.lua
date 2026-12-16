---@class AgentGenerateHover
local M = {}

local RADIUS = 10
local LIMIT = 12
local CHARS = 1500
local METHOD = "textDocument/hover"

---@param buf integer
---@param row integer
---@return { [1]: integer, [2]: integer }[]
local function identifiers_near(buf, row)
  local ok, parser = pcall(vim.treesitter.get_parser, buf)
  if not ok or not parser then return {} end
  local root = parser:parse()[1]:root()
  local first, last = row - RADIUS, row + RADIUS
  local seen, out = {}, {}
  ---@param node TSNode
  local function walk(node)
    if #out >= LIMIT then return end
    local sr, _, er = node:range()
    if er < first or sr > last then return end
    if node:named_child_count() == 0 and node:type():find("identifier") then
      local text = vim.treesitter.get_node_text(node, buf)
      if not seen[text] then
        seen[text] = true
        table.insert(out, { node:start() })
      end
      return
    end
    for child in node:iter_children() do
      if child:named() then walk(child) end
    end
  end
  walk(root)
  return out
end

---@param results table<integer, { result?: { contents?: any } }>
---@param seen    table<string, true>
---@param hovers  string[]
local function add(results, seen, hovers)
  for _, r in pairs(results) do
    local contents = r.result and r.result.contents
    if contents then
      local text = vim.trim(table.concat(vim.lsp.util.convert_input_to_markdown_lines(contents), "\n"))
      if text ~= "" and not seen[text] then
        seen[text] = true
        table.insert(hovers, text:sub(1, CHARS))
      end
    end
  end
end

---@param buf integer
---@param p   { [1]: integer, [2]: integer }
---@param on_results fun(results: table)
---@return fun() cancel
local function request(buf, p, on_results)
  return vim.lsp.buf_request_all(buf, METHOD, function (client)
    return {
      textDocument = vim.lsp.util.make_text_document_params(buf),
      position = vim.lsp.util.make_given_range_params(
        { p[1] + 1, p[2] }, { p[1] + 1, p[2] }, buf, client.offset_encoding
      ).range.start
    }
  end, on_results)
end

---@class agent.gen.Hovers
---@field task  vim.async.Task<nil>
---@field found string[] fills as answers arrive, so a caller that stops waiting keeps what came

--- Asks for hover text on identifiers near `row`.
---@param buf integer
---@param row integer
---@return agent.gen.Hovers
function M.start(buf, row)
  local found, seen = {}, {}
  ---@async
  local function collect()
    local positions = identifiers_near(buf, row)
    if #positions == 0 or #vim.lsp.get_clients({ bufnr = buf, method = METHOD }) == 0 then return end
    vim.async.await(function (done)
      local left = #positions
      local cancels = vim.tbl_map(function (p)
        return request(buf, p, function (results)
          add(results, seen, found)
          left = left - 1
          if left == 0 then done() end
        end)
      end, positions)
      return {
        close = function (_, closed)
          for _, cancel in ipairs(cancels) do cancel() end
          if closed then closed() end
        end
      }
    end)
  end
  return { task = vim.async.run(collect), found = found }
end

--- What arrived by the time all answered or `ms` passed. Requests still
--- out are cancelled.
---@async
---@param hovers agent.gen.Hovers
---@param ms     integer
---@return string[]
function M.wait(hovers, ms)
  pcall(vim.async.timeout, ms, hovers.task)
  vim.async.await(1, vim.schedule)
  return hovers.found
end

---@param hovers agent.gen.Hovers
function M.cancel(hovers)
  hovers.task:close()
end

return M
