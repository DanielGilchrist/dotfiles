require("lsp.activity").setup()

vim.diagnostic.config({
  virtual_text = false
})

vim.g.autoformat = true

vim.api.nvim_create_autocmd("BufWritePre", {
  group = vim.api.nvim_create_augroup("LspAutoFormat", {}),
  callback = function (ev)
    local buf = ev.buf
    local baf = vim.b[buf].autoformat

    if baf == false or (baf == nil and not vim.g.autoformat) then
      return
    end

    local clients = vim.lsp.get_clients({ bufnr = buf, method = "textDocument/formatting" })
    if #clients > 0 then
      vim.lsp.buf.format({ bufnr = buf })
    end
  end
})

vim.api.nvim_create_autocmd("LspAttach", {
  callback = function (ev)
    local buf = ev.buf
    ---@param mode string | string[]
    ---@param lhs  string
    ---@param rhs  string | function
    ---@param desc string
    ---@param opts? vim.keymap.set.Opts
    local map = function (mode, lhs, rhs, desc, opts)
      vim.keymap.set(mode, lhs, rhs, vim.tbl_extend("force", { buf = buf, desc = desc }, opts or {}))
    end

    map("n", "gd", function () Snacks.picker.lsp_definitions() end, "Go to Definition")
    map("n", "gr", function () Snacks.picker.lsp_references() end, "References", { nowait = true })
    map("n", "gI", function () Snacks.picker.lsp_implementations() end, "Go to Implementation")
    map("n", "gy", function () Snacks.picker.lsp_type_definitions() end, "Go to Type Definition")
    map("n", "gD", vim.lsp.buf.declaration, "Go to Declaration")
    map("n", "gK", vim.lsp.buf.signature_help, "Signature Help")
    map("i", "<c-k>", vim.lsp.buf.signature_help, "Signature Help")
    map("n", "K", function () vim.lsp.buf.hover({ border = "rounded" }) end, "Hover")

    map("n", "<leader>ca", vim.lsp.buf.code_action, "Code Action")
    map("n", "<leader>cr", vim.lsp.buf.rename, "Rename")
    map("n", "<leader>cc", vim.lsp.codelens.run, "Run Codelens")
    map("n", "<leader>cC", function () vim.lsp.codelens.enable(true) end, "Refresh Codelens")
    map("n", "<leader>cd", vim.diagnostic.open_float, "Line Diagnostics")
    map("n", "<leader>cf", function () vim.lsp.buf.format({ async = true }) end, "Format")

    map("n", "<leader>uf", function ()
      vim.g.autoformat = not vim.g.autoformat
      vim.notify("Autoformat (global): " .. (vim.g.autoformat and "enabled" or "disabled"))
    end, "Toggle Autoformat (Global)"
    )

    map("n", "<leader>uF", function ()
      vim.b[buf].autoformat = not vim.b[buf].autoformat
      vim.notify("Autoformat (buffer): " .. (vim.b[buf].autoformat and "enabled" or "disabled"))
    end, "Toggle Autoformat (Buffer)"
    )

    require("utils.which_key").refresh_triggers(buf)
  end
})

vim.api.nvim_create_autocmd("LspAttach", {
  group = vim.api.nvim_create_augroup("RubyLspSymbolsFromSorbet", {}),
  desc = "Ruby LSP and Sorbet both list document symbols, so keep only Sorbet's",
  callback = function (ev)
    local ruby_lsp = vim.lsp.get_clients({ bufnr = ev.buf, name = "ruby_lsp" })[1]
    local sorbet = vim.lsp.get_clients({ bufnr = ev.buf, name = "sorbet" })[1]

    if ruby_lsp and ruby_lsp.server_capabilities and sorbet then
      ruby_lsp.server_capabilities.documentSymbolProvider = false
    end
  end
})

vim.lsp.enable({
  "arduino_language_server",
  "heucristic",
  "gopls",
  "kotlin_lsp",
  "emmylua_ls",
  "rubocop",
  "ruby_lsp",
  "rust_analyzer",
  "sorbet",
  "sourcekit",
  "tsgo",
  "yamlls",
  "zls"
})
