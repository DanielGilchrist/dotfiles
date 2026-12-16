--- A tiny test runner: `test` runs at once, failures are collected.
local M = {}

local passed, failed = 0, {}
local current = ""

---@param name string
function M.file(name)
  current = name
end

---@param name string
---@param fn   fun()
function M.test(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  require("helpers").reset()
  if ok then
    passed = passed + 1
    io.stdout:write("ok   ", current, ": ", name, "\n")
  else
    table.insert(failed, name)
    io.stdout:write("FAIL ", current, ": ", name, "\n", tostring(err), "\n")
  end
end

---@param actual   any
---@param expected any
---@param what?    string
function M.eq(actual, expected, what)
  if vim.deep_equal(actual, expected) then return end
  error(("%s\nexpected: %s\n  actual: %s"):format(what or "not equal", vim.inspect(expected), vim.inspect(actual)), 2)
end

---@param cond any
---@param what string
function M.ok(cond, what)
  if not cond then error(what, 2) end
end

---@return integer exit code
function M.report()
  io.stdout:write(("\n%d passed, %d failed\n"):format(passed, #failed))
  return #failed == 0 and 0 or 1
end

return M
