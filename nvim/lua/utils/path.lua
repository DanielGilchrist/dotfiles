return {
  ---Find the project root by walking up from the current buffer
  ---@param markers? string[] File/dir names that identify a project root (default: { ".git" })
  ---@return string # Project root path, falls back to cwd
  root = function (markers)
    return vim.fs.root(0, markers or { ".git" }) or vim.uv.cwd() or error("FAAAAAAAAAAH")
  end,
  ---Last path segment, ignoring a trailing slash
  ---@param path string
  ---@return string
  basename = function (path)
    return vim.fs.basename((path:gsub("/+$", ""))) or ""
  end
}
