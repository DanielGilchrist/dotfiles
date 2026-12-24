local M = {}

---@param buf integer
---@return string
function M.text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

--- The file a buffer holds, with symlinks resolved, or the one it will be
--- written to. Nil for an unnamed buffer and for one whose name isn't a path,
--- like a terminal or a scratch buffer.
---@param buf integer
---@return string?
function M.file_path(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local buftype = vim.bo[buf].buftype
  if name == "" or not (buftype == "" or buftype == "help") then return nil end
  return vim.uv.fs_realpath(name) or name
end

return M
