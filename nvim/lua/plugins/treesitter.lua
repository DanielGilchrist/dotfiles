return {
  "nvim-treesitter/nvim-treesitter",
  branch = "main",
  lazy = false,
  build = ":TSUpdate",
  config = function ()
    local ts_path = vim.fn.stdpath("data") .. "/lazy/nvim-treesitter/runtime"
    if vim.uv.fs_stat(ts_path) then
      vim.opt.rtp:append(ts_path)
    end

    local treesitter = require("nvim-treesitter")
    local languages = require("config.treesitter_languages")

    local function register_parsers()
      local parsers = require("nvim-treesitter.parsers")
      for _, language in ipairs(languages) do
        if language.parser then
          parsers[language.name] = language.parser
        end
      end
    end

    register_parsers()

    vim.api.nvim_create_autocmd("User", {
      pattern = "TSUpdate",
      callback = register_parsers
    })

    for _, language in ipairs(languages) do
      if language.filetypes then
        vim.treesitter.language.register(language.name, language.filetypes)
      end

      if language.injected and not vim.list_contains(treesitter.get_installed(), language.name) then
        treesitter.install(language.name)
      end
    end

    vim.api.nvim_create_autocmd("FileType", {
      callback = function (args)
        local lang = vim.treesitter.language.get_lang(args.match)
        local missing = lang and not vim.list_contains(treesitter.get_installed(), lang)
          and vim.list_contains(treesitter.get_available(), lang)

        if missing then
          treesitter.install(lang):await(function ()
            vim.schedule(function ()
              if vim.api.nvim_buf_is_valid(args.buf) then
                pcall(vim.treesitter.start, args.buf)
              end
            end)
          end)
          return
        end

        pcall(vim.treesitter.start, args.buf)
      end
    })
  end
}
