local autocmd = vim.api.nvim_create_autocmd

-- Highlight on yank and put
autocmd({ "TextYankPost", "TextPutPost" }, {
  callback = function ()
    vim.hl.hl_op()
  end
})

-- Resize splits on window resize
autocmd("VimResized", {
  callback = function ()
    local current_tab = vim.fn.tabpagenr()
    vim.cmd("tabdo wincmd =")
    vim.cmd("tabnext " .. current_tab)
  end
})

-- Go to last cursor position when opening a buffer
autocmd("BufReadPost", {
  callback = function (ev)
    local exclude = { "gitcommit" }
    local buf = ev.buf
    if vim.list_contains(exclude, vim.bo[buf].filetype) or vim.b[buf]._last_loc then
      return
    end
    vim.b[buf]._last_loc = true
    local mark = vim.api.nvim_buf_get_mark(buf, '"')
    local lcount = vim.api.nvim_buf_line_count(buf)
    if mark[1] > 0 and mark[1] <= lcount then
      pcall(vim.api.nvim_win_set_cursor, 0, mark)
    end
  end
})

-- Close certain filetypes with q
autocmd("FileType", {
  pattern = { "help", "notify", "checkhealth", "qf", "man", "grug-far" },
  callback = function (ev)
    vim.bo[ev.buf].buflisted = false
    vim.keymap.set("n", "q", "<cmd>close<cr>", { buf = ev.buf, silent = true })
  end
})

-- Strip trailing whitespace on save
autocmd("BufWritePre", {
  pattern = "*",
  callback = function ()
    local view = vim.fn.winsaveview()
    vim.cmd([[keeppatterns %s/\s\+$//e]])
    vim.fn.winrestview(view)
  end
})

-- Relative number toggle in insert mode
autocmd({ "InsertEnter", "InsertLeave" }, {
  callback = function (ev)
    vim.o.relativenumber = ev.event == "InsertLeave"
  end
})

for _, existing in ipairs(vim.api.nvim_get_autocmds({ group = "nvim.terminal", event = "TermClose" })) do
  if existing.id and existing.desc == 'Displays the "[Process exited]" virtual text' then
    vim.api.nvim_del_autocmd(existing.id)
  end
end

-- Dashboard command
vim.api.nvim_create_user_command("Dashboard", function ()
  Snacks.dashboard()
end, {}
)
