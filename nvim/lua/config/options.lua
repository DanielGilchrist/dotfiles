vim.o.autoread = true
vim.o.autowrite = true
vim.o.clipboard = vim.env.SSH_TTY and "" or "unnamedplus"
vim.o.cmdheight = 0
vim.o.completeopt = "menu,menuone,noselect"
vim.o.conceallevel = 2
vim.o.confirm = true
vim.o.cursorline = true
vim.o.expandtab = true
vim.o.fillchars = "diff:╱,eob: "
vim.o.grepformat = "%f:%l:%c:%m"
vim.o.grepprg = "rg --vimgrep"
vim.o.ignorecase = true
vim.o.inccommand = "nosplit"
vim.o.laststatus = 3
vim.o.list = true
vim.o.mouse = "a"
vim.o.number = true
vim.o.relativenumber = true
vim.o.pumblend = 10
vim.o.pumheight = 10
vim.o.scrolloff = 4
vim.o.shiftround = true
vim.o.shiftwidth = 2
vim.o.shortmess = vim.o.shortmess .. "WIcC"
vim.o.showmode = false
vim.o.sidescrolloff = 8
vim.o.signcolumn = "auto"
vim.o.smartcase = true
vim.o.smartindent = true
vim.o.splitbelow = true
vim.o.splitkeep = "screen"
vim.o.splitright = true
vim.o.tabstop = 2
vim.o.termguicolors = true
vim.o.timeoutlen = 300
vim.o.undofile = true
vim.o.undolevels = 10000
vim.o.updatetime = 200
vim.o.virtualedit = "block"
vim.o.wildmode = "longest:full,full"
vim.o.winminwidth = 5
vim.o.wrap = false

vim.g.markdown_recommended_style = 0

if vim.g.neovide then
  vim.o.guifont = "JetBrainsMono NF:h14.4"
  vim.g.neovide_fullscreen = true
  vim.g.neovide_confirm_quit = true
  vim.g.neovide_hide_mouse_when_typing = true
  vim.g.neovide_cursor_animation_length = 0.05
  vim.g.neovide_cursor_trail_size = 0.5
  vim.g.neovide_cursor_smooth_blink = true
  vim.g.neovide_cursor_vfx_mode = "railgun"
end

require("vim._core.ui2").enable({})
