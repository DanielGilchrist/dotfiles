local notify = require("utils.notify")
local is = require("utils.is")
local ui = require("utils.ui")
local scratchpads_dir = vim.fs.normalize("~/.local/share/scratchpads") .. "/"

---@param title        string
---@param on_selected? fun(selected: snacks.picker.Item[])
local function scratch_search(title, on_selected)
  ---@type fun(picker: snacks.Picker)?
  local confirm
  if on_selected then
    local handle_selected = on_selected

    ---@param picker snacks.Picker
    confirm = function (picker)
      local selected = picker:selected({ fallback = true })
      picker:close()
      handle_selected(selected)
    end
  end

  Snacks.picker.files({
    title = title,
    dirs = { scratchpads_dir },
    hidden = false,
    confirm = confirm
  })
end

---@param count     integer
---@param extension string
---@return string
local function build_new_filename(count, extension)
  return scratchpads_dir .. "scratch" .. count .. extension
end

---@return boolean
local function scratchpads_dir_empty()
  for name in vim.fs.dir(scratchpads_dir) do
    if not vim.startswith(name, ".") then
      return false
    end
  end

  return true
end

-- Scratchpads are shared across nvim instances. A name with a live swapfile
-- is likely open (unsaved) in another instance even if the file doesn't exist
-- on disk yet, so treat it as taken to avoid E325 on `:edit`.
---@param filename string
---@return boolean
local function swapfile_exists(filename)
  local swap_dir = vim.fn.stdpath("state") .. "/swap/"
  local encoded = vim.fn.fnamemodify(filename, ":p"):gsub("/", "%%")
  return is.not_empty(vim.fn.glob(swap_dir .. encoded .. ".sw*"))
end

---@param extension string
local function create_scratchpad(extension)
  vim.fs.mkdir(scratchpads_dir, { parents = true })

  local count = 1
  local filename = build_new_filename(count, extension)

  while is.file_readable(filename) or swapfile_exists(filename) do
    count = count + 1
    filename = build_new_filename(count, extension)
  end

  vim.cmd.edit({ args = { filename } })
end

local function new_scratchpad()
  vim.ui.select({
    { lang = "Ruby", ext = ".rb" },
    { lang = "Crystal", ext = ".cr" },
    { lang = "JavaScript", ext = ".js" },
    { lang = "Markdown", ext = ".md" },
    { lang = "SQL", ext = ".sql" },
    { lang = "Text", ext = ".txt" },
    { lang = "Bash", ext = ".sh" },
    { lang = "Fish", ext = ".fish" },
    { lang = "JSON", ext = ".json" },
    { lang = "JSONC", ext = ".jsonc" }
  },
    {
      prompt = "Select a language",
      format_item = function (item)
        return item.lang
      end
    }, function (choice)
      if choice then
        create_scratchpad(choice.ext)
      end
    end)
end

local function open_scratchpad()
  if scratchpads_dir_empty() then
    notify.warn("No scratchpads have been created. Create one with `:ScratchNew`.")
  else
    scratch_search("Search Scratchpads")
  end
end

---@param filename string
---@return boolean
local function valid_scratch_file(filename)
  return is.not_empty(filename) and is.file_readable(filename) and vim.startswith(filename, scratchpads_dir)
end

local function rename_scratchpad()
  local old_filename = vim.api.nvim_buf_get_name(0)

  if not valid_scratch_file(old_filename) then
    notify.error(old_filename .. " is not a scratch file!")
    return
  end

  vim.ui.input({
    prompt = "New name: ",
    default = vim.fn.fnamemodify(old_filename, ":t")
  },
    function (new_name)
      if new_name then
        local new_filename = scratchpads_dir .. new_name

        local renamed, err = vim.uv.fs_rename(old_filename, new_filename)

        if not renamed then
          notify.error("Failed to rename " .. old_filename .. ": " .. err)
          return
        end

        vim.cmd.bdelete({ bang = true })
        vim.cmd.edit({ args = { new_filename } })
        notify.info("Scratchpad renamed from " .. old_filename .. " to " .. new_filename)
      end
    end)
end

local function remove_scratchpad()
  ---@param selected snacks.picker.Item[]
  local function delete_scratchpads(selected)
    if not selected or #selected == 0 then
      notify.warn("No scratchpads selected for removal!")
      return
    end

    local files_to_delete = {}
    for i, file in ipairs(selected) do
      files_to_delete[i] = file.text
    end

    ui.confirm("Remove selected scratchpads?", function (choice)
      if choice == "Ok" then
        for _, file in ipairs(files_to_delete) do
          local removed, err = vim.uv.fs_unlink(file)
          if not removed then
            notify.error(string.format("Failed to remove %s: %s", file, err))
          else
            notify.info(string.format("Removed %s", file))
          end
        end
      else
        notify.warn("Action to remove scratchpads cancelled.")
      end
    end)
  end

  scratch_search("Delete Scratchpad", delete_scratchpads)
end

return { new = new_scratchpad, open = open_scratchpad, rename = rename_scratchpad, remove = remove_scratchpad }
