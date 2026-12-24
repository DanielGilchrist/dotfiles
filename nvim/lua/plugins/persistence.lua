return {
  "folke/persistence.nvim",
  event = "VeryLazy",
  opts = {},
  init = function ()
    -- persistence.nvim wraps `:mks!`, which saves whatever is in
    -- `sessionoptions`. The default includes `terminal`, which saves
    -- transient `:terminal …` buffers (Snacks terminals, lazygit, the
    -- agent sessions, etc.). Restoring them re-spawns those processes with
    -- no args. Strip it globally.
    vim.opt.sessionoptions:remove("terminal")
    -- Don't restore tab pages either — agent_nvim creates per-agent tabs
    -- that we don't want re-spawned (often empty) on the next launch.
    vim.opt.sessionoptions:remove("tabpages")
  end
}
