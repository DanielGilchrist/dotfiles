local notify = require("utils.notify")
local cmd = require("utils.cmd")

---@param output string
---@return string[]
local function parse_srb_errors(output)
  local files = {}
  local seen = {}

  for line in output:gmatch("[^\r\n]+") do
    local file = line:match("^([^:]+):%d+:")
    if file and not seen[file] then
      table.insert(files, file)
      seen[file] = true
    end
  end

  return files
end

---@param files string[]
local function open_files_in_new_tab(files)
  vim.system(vim.list_extend({ "wezterm", "cli", "spawn", "--cwd", vim.uv.cwd(), "--", "nvim" }, files))
  notify.info(string.format("Opened %d files in new tab", #files))
end

---@param output utils.cmd.Output
local function on_exit(output)
  if output.code == 0 then
    notify.info("No type errors found!")
    return
  end

  local files = parse_srb_errors(output.stdout .. output.stderr)

  if #files > 0 then
    open_files_in_new_tab(files)
  else
    notify.error("Failed to parse srb tc output")
  end
end

local function run_srb_tc()
  cmd.run("bundle", { "exec", "srb", "tc" }, on_exit, { progress = "Running bundle exec srb tc..." })
end

return { run = run_srb_tc }
