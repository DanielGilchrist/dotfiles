vim.api.nvim_create_user_command("GHPurgeForce", function ()
  require("shoo").purge()
end, {}
)
