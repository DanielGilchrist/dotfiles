local notify = require("utils.notify")
local cmd = require("utils.cmd")

---@param callback fun(gems: string[])
local function fetch_gem_list(callback)
  ---@param output utils.cmd.Output
  local function on_exit(output)
    local gems = vim.split(vim.trim(output.stdout), "\n", { trimempty = true })

    if output.code ~= 0 or #gems == 0 then
      local message = vim.trim(output.stderr)
      notify.error(message ~= "" and message or "Unknown error. Likely an issue with `bundle` command.")
      return
    end

    callback(gems)
  end

  cmd.run("bundle", { "list", "--name-only" }, on_exit, {
    progress = "Fetching gem list for " .. vim.fs.basename(vim.uv.cwd()) .. "..."
  })
end

local function open_gem()
  ---@param picker snacks.Picker
  ---@param item   snacks.picker.Item?
  local function open_selected_gem(picker, item)
    picker:close()

    if item then
      vim.system({ "wezterm", "cli", "spawn", "--cwd", vim.uv.cwd(), "--", "bundle", "open", item.text })
    end
  end

  fetch_gem_list(function (gems)
    local items = vim.tbl_map(function (gem)
      return { text = gem }
    end, gems)

    Snacks.picker.pick({
      items = items,
      format = "text",
      preview = "none",
      source = "Bundle Open",
      confirm = open_selected_gem,
      layout = {
        preset = "vscode"
      }
    })
  end)
end

return { open = open_gem }
