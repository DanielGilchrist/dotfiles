return {
  "RRethy/nvim-treesitter-endwise",
  dependencies = { "nvim-treesitter/nvim-treesitter" },
  event = { "BufReadPre", "BufNewFile" },
  config = function ()
    vim.api.nvim_create_autocmd("User", {
      pattern = "PreNvimTreesitterEndwiseCR",
      callback = function ()
        local parser = vim.treesitter.get_parser(0, nil, { error = false })
        if parser then parser:parse() end
      end
    })
  end
}
