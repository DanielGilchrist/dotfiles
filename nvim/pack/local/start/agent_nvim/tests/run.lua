local root = vim.fn.getcwd()
vim.opt.runtimepath:prepend(root)
package.path = table.concat({
  root .. "/tests/?.lua",
  vim.fs.normalize(root .. "/../../../../lua") .. "/?.lua",
  package.path
}, ";")

vim.o.showmode = false
require("helpers").install()

local t = require("t")
for _, spec in ipairs(vim.fn.glob(root .. "/tests/*_spec.lua", false, true)) do
  t.file(vim.fn.fnamemodify(spec, ":t:r"))
  dofile(spec)
end
os.exit(t.report())
