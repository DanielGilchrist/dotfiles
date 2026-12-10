return {
  cmd = { "bundle", "exec", "srb", "tc", "--lsp" },
  filetypes = { "ruby" },
  workspace_required = true,
  init_options = {
    supportsOperationNotifications = true
  },
  handlers = {
    ["sorbet/showOperation"] = require("lsp.activity").sorbet_show_operation
  },
  root_dir = function (bufnr, on_dir)
    local root = vim.fs.root(bufnr, function (name, path)
      return name == "sorbet" and vim.uv.fs_stat(path .. "/sorbet/config") ~= nil
    end)
    if root then
      on_dir(root)
    end
  end
}
