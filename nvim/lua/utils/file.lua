local M = {}

--- Read the contents of a file
---@param path string
---@return string?
M.read = function (path)
  local file = io.open(path, "r")

  if not file then
    return nil
  end

  local contents = file:read("*a")
  file:close()

  return contents
end

---@param path     string
---@param mode     "w" | "a"
---@param contents string
---@return boolean
local function put(path, mode, contents)
  local file = io.open(path, mode)

  if not file then
    return false
  end

  file:write(contents)
  file:close()

  return true
end

--- Replace the contents of a file, creating it if needed
---@param path     string
---@param contents string
---@return boolean # false if the file could not be opened for writing
M.write = function (path, contents)
  return put(path, "w", contents)
end

--- Append to a file, creating it if needed
---@param path     string
---@param contents string
---@return boolean # false if the file could not be opened for writing
M.append = function (path, contents)
  return put(path, "a", contents)
end

--- The lines Neovim shows for the contents of a file, except that those of a dos
--- file keep their \r. They are converted before they are split, as a line break
--- in UTF-16 is two bytes
---@param bytes     string
---@param encoding? string a `fileencoding`, UTF-8 when nil or empty
---@return string[]
M.lines = function (bytes, encoding)
  local text = bytes
  if encoding and encoding ~= "" and encoding ~= "utf-8" then text = vim.iconv(bytes, encoding, "utf-8") or bytes end
  text = text:gsub("^\239\187\191", ""):gsub("\n$", "")
  return vim.split(text, "\n", { plain = true })
end

return M
