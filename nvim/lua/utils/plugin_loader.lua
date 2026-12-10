local is = require("utils.is")

local M = {}

--- Iterate through all Lua modules in a config directory
---@param dir_path string                           Relative path from lua/ directory (e.g. "plugins/lsp/servers")
---@param callback fun(module: table, name: string) Callback for each loaded module
M.each_config = function (dir_path, callback)
  local full_path = vim.fn.stdpath("config") .. "/lua/" .. dir_path

  local names = {}
  for file, kind in vim.fs.dir(full_path) do
    local name = file:match("^(.+)%.lua$")

    if kind ~= "directory" and name and name ~= "init" then
      table.insert(names, name)
    end
  end
  table.sort(names)

  for _, name in ipairs(names) do
    local module = require(dir_path:gsub("/", ".") .. "." .. name)
    if is.table(module) then
      callback(module, name)
    end
  end
end

return M
