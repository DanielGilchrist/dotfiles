---@class TreesitterLanguage
---@field name string
---@field parser? table install_info for parsers nvim-treesitter doesn't ship
---@field filetypes? string[] filetypes that should use this language
---@field injected? boolean only ever embedded in other languages, so no filetype triggers its install

---Add an entry here to register a language. Queries that customise a language
---(including injections into it) live in `after/queries/<language>/`.
---@type TreesitterLanguage[]
return {
  {
    name = "crystal",
    filetypes = { "cr" },
    parser = {
      install_info = {
        url = "https://github.com/crystal-lang-tools/tree-sitter-crystal",
        revision = "50ca9e6fcfb16a2cbcad59203cfd8ad650e25c49",
        queries = "queries/nvim"
      }
    }
  },
  {
    name = "haml",
    parser = {
      install_info = {
        url = "https://github.com/vitallium/tree-sitter-haml",
        revision = "3ea15266a86dc4d921e8a2c2213d1ca15661d7ba",
        queries = "queries"
      }
    }
  },
  { name = "rbs", injected = true },
  {
    name = "sorbet_comment",
    injected = true,
    parser = {
      install_info = {
        path = vim.fn.stdpath("config") .. "/parsers/sorbet_comment",
        queries = "queries",
        generate = true,
        generate_from_json = false
      }
    }
  }
}
