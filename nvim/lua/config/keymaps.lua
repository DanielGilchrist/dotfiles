local cmd = require("utils.cmd")
local notify = require("utils.notify")
local is = require("utils.is")

local map = vim.keymap.set
---@param keys string
---@return string
local leader = function (keys) return "<leader>" .. keys end

-- Better up/down with wrapped lines
map({ "n", "x" }, "j", "v:count == 0 ? 'gj' : 'j'", { expr = true, silent = true })
map({ "n", "x" }, "k", "v:count == 0 ? 'gk' : 'k'", { expr = true, silent = true })

-- Window navigation
map("n", "<C-h>", "<C-w>h", { desc = "Go to Left Window" })
map("n", "<C-j>", "<C-w>j", { desc = "Go to Lower Window" })
map("n", "<C-k>", "<C-w>k", { desc = "Go to Upper Window" })
map("n", "<C-l>", "<C-w>l", { desc = "Go to Right Window" })

-- Window resize
map("n", "<A-Up>", "<cmd>resize +2<cr>", { desc = "Increase Window Height" })
map("n", "<A-Down>", "<cmd>resize -2<cr>", { desc = "Decrease Window Height" })
map("n", "<A-Left>", "<cmd>vertical resize -2<cr>", { desc = "Decrease Window Width" })
map("n", "<A-Right>", "<cmd>vertical resize +2<cr>", { desc = "Increase Window Width" })

-- Move lines
map("n", "<A-j>", "<cmd>execute 'move .+' . v:count1<cr>==", { desc = "Move Down" })
map("n", "<A-k>", "<cmd>execute 'move .-' . (v:count1 + 1)<cr>==", { desc = "Move Up" })
map("i", "<A-j>", "<esc><cmd>m .+1<cr>==gi", { desc = "Move Down" })
map("i", "<A-k>", "<esc><cmd>m .-2<cr>==gi", { desc = "Move Up" })
map("v", "<A-j>", ":<C-u>execute \"'<,'>move '>+\" . v:count1<cr>gv=gv", { desc = "Move Down" })
map("v", "<A-k>", ":<C-u>execute \"'<,'>move '<-\" . (v:count1 + 1)<cr>gv=gv", { desc = "Move Up" })

-- Buffer navigation
map("n", "<S-h>", "<cmd>bprevious<cr>", { desc = "Prev Buffer" })
map("n", "<S-l>", "<cmd>bnext<cr>", { desc = "Next Buffer" })

map("n", leader("bd"), function () Snacks.bufdelete() end, { desc = "Delete Buffer" })
map("n", leader("bD"), function () Snacks.bufdelete.all() end, { desc = "Delete All Buffers" })
map("n", leader("bo"), function () Snacks.bufdelete.other() end, { desc = "Delete Other Buffers" })

-- Clear search highlight
map("n", "<Esc>", "<cmd>nohlsearch<cr><Esc>", { desc = "Clear Search Highlight" })

-- Better indenting (stay in visual mode)
map("v", "<", "<gv")
map("v", ">", ">gv")

-- Quit
map("n", leader("qq"), "<cmd>qa<cr>", { desc = "Quit All" })

-- Windows
map("n", leader("-"), "<C-W>s", { desc = "Split Below" })
map("n", leader("|"), "<C-W>v", { desc = "Split Right" })

-- Terminal
map("t", "<Esc><Esc>", "<C-\\><C-n>", { desc = "Exit Terminal Mode" })

-- Navigation
map("n", leader("to"), "<cmd>TestOpen<cr>", { desc = "Switch to/from test file" })

-- Debug trace
local ruby_trace = { 'puts "#" * 90', "puts caller", 'puts "#" * 90' }

---@type table<string, string[]>
local trace_lines = {
  ruby = ruby_trace,
  crystal = ruby_trace,
  haml = { '- puts "#" * 90', "- puts caller", '- puts "#" * 90' },
  eruby = { '<% puts "#" * 90 %>', "<% puts caller %>", '<% puts "#" * 90 %>' },
  rust = {
    'println!("{}", "#".repeat(90));',
    'eprintln!("{:?}", std::backtrace::Backtrace::capture());',
    'println!("{}", "#".repeat(90));'
  },
  go = { 'fmt.Println(strings.Repeat("#", 90))', "debug.PrintStack()", 'fmt.Println(strings.Repeat("#", 90))' },
  lua = { 'print(string.rep("#", 90))', "print(debug.traceback())", 'print(string.rep("#", 90))' }
}

map("n", leader("wtf"), function ()
  local ft = vim.bo.filetype
  ---@type string[]?
  local lines = trace_lines[ft]
  if lines then
    local indent = vim.api.nvim_get_current_line():match("^%s*")
    local row = vim.api.nvim_win_get_cursor(0)[1]
    vim.api.nvim_put(vim.tbl_map(function (line) return indent .. line end, lines), "l", true, false)
    vim.api.nvim_win_set_cursor(0, { row + #lines, 0 })
  else
    print("No <leader>wtf definition for '" .. ft .. "'")
  end
end, { desc = "fuck?" }
)

-- Copy file path
map("n", leader("bc"), function ()
  local path = vim.fn.expand("%:.")
  vim.fn.setreg("+", path)
  notify.info("Copied " .. path .. " to clipboard")
end, { desc = "Copy relative file path" }
)

-- Spotify
---@param flags string[]
local function playback(flags)
  cmd.run("spotatui", vim.list_extend({ "playback" }, flags), function (output)
    local error_message = output.stderr
    if is.empty(error_message) then return end
    if string.find(error_message, "no") and string.find(error_message, "playback") then
      notify.warn("A song isn't currently playing.")
    else
      notify.error(string.format("Unhandled error: \"%s\"", error_message))
    end
  end)
end

map("n", leader("mo"), function () Snacks.terminal.toggle("spotify") end, { desc = "Open spotify" })
map("n", leader("mn"), function () playback({ "--next" }) end, { desc = "Next song" })
map("n", leader("mp"), function () playback({ "--previous" }) end, { desc = "Previous song" })
map("n", leader("mt"), function () playback({ "play-pause" }) end, { desc = "Toggle play/pause" })
map("n", leader("mf"), function () playback({ "seek", "10000" }) end, { desc = "Fast-forward 10s" })
map("n", leader("mb"), function () playback({ "seek", "--", "-10000" }) end, { desc = "Rewind 10s" })

-- Toggle zoom + focus on any terminal window in the current tab. From any
-- window: jump to the first terminal, max it, drop into insert mode. Press
-- again: rebalance the splits and restore focus to where you came from.
---@type { prev_win: integer }?
local term_zoom_state
map({ "n", "i", "t", "x" }, "<C-,>", function ()
  if term_zoom_state then
    vim.cmd("stopinsert")
    vim.cmd("wincmd =")
    if term_zoom_state.prev_win and vim.api.nvim_win_is_valid(term_zoom_state.prev_win) then
      vim.api.nvim_set_current_win(term_zoom_state.prev_win)
    end
    term_zoom_state = nil
    return
  end

  local term_win
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(win)].buftype == "terminal" then
      term_win = win
      break
    end
  end
  if not term_win then return end

  term_zoom_state = { prev_win = vim.api.nvim_get_current_win() }
  vim.api.nvim_set_current_win(term_win)
  vim.cmd("resize")
  vim.cmd("vertical resize")
  vim.cmd("startinsert")
end, { desc = "Toggle terminal zoom + focus", silent = true }
)

---@type { last: snacks.win? }
local terminal_state = { last = nil }

map("t", "<C-;>", function ()
  local buf = vim.api.nvim_get_current_buf()
  for _, terminal in pairs(Snacks.terminal.list()) do
    if terminal.buf == buf then
      terminal_state.last = terminal
      terminal:hide()
      return
    end
  end
end, { desc = "Toggle Terminal" }
)

map("n", "<C-;>", function ()
  local terminal = terminal_state.last
  if terminal then
    terminal:show()
  end
end, { desc = "Toggle Terminal" }
)

map("n", leader("gg"), function ()
  Snacks.lazygit({
    cwd = require("utils.path").root(),
    config = {
      os = {
        -- lazygit's nvim-remote preset uses --remote-tab, which opens files in a new tab page. --remote opens in the current window instead.
        edit = 'nvim --server "$NVIM" --remote-send "q" && nvim --server "$NVIM" --remote {{filename}}',
        editAtLine = 'nvim --server "$NVIM" --remote-send "q" && nvim --server "$NVIM" --remote {{filename}} && nvim --server "$NVIM" --remote-send ":{{line}}<CR>"'
      }
    }
  })
end, { desc = "Lazygit" }
)
map("n", leader("ts"), function () Snacks.terminal.toggle("tetrigo") end, { desc = "Launch Tetris" })

-- Rendered via snacks image (kitty graphics protocol) because nvim's terminal
-- emulator strips sixel sequences, so img2sixel in a terminal buffer shows nothing.
map("n", leader("tp"), function ()
  ---@param output utils.cmd.Output
  local function slideshow(output)
    ---@type string[]
    local photos = vim.tbl_filter(function (line) return vim.startswith(line, "/") end, vim.split(output.stdout, "\n"))
    if #photos == 0 then
      notify.warn("No clockin photos found")
      return
    end

    ---@return string
    local random_photo = function ()
      return photos[math.random(#photos)] --[[@as string]]
    end
    local advance ---@type fun()

    local win = Snacks.win({
      width = 44,
      height = 22,
      border = "rounded",
      keys = {
        q = "close",
        n = { "n", function () advance() end, desc = "Next photo" }
      },
      bo = { buftype = "nofile", bufhidden = "wipe" }
    })

    ---@param photo    string
    ---@param on_size  fun(width: integer?, height: integer?)
    local function photo_size_in_cells(photo, on_size)
      vim.system({ "sips", "-g", "pixelWidth", "-g", "pixelHeight", photo }, { text = true }, function (out)
        vim.schedule(function ()
          local dimensions = out.stdout or ""
          local pixel_width = tonumber(dimensions:match("pixelWidth: (%d+)"))
          local pixel_height = tonumber(dimensions:match("pixelHeight: (%d+)"))
          if not (pixel_width and pixel_height) then
            on_size(nil, nil)
            return
          end

          local terminal = Snacks.image.terminal.size()
          local width = pixel_width / terminal.cell_width
          local height = pixel_height / terminal.cell_height
          local scale = math.min(80 / width, 30 / height, 1)

          on_size(math.max(math.floor(width * scale), 8), math.max(math.floor(height * scale), 4))
        end)
      end)
    end

    ---@param width  integer
    ---@param height integer
    local function set_window_size(width, height)
      local window = assert(win.win, "window is not open")
      vim.api.nvim_win_set_config(window, {
        relative = "editor",
        width = width,
        height = height,
        row = math.floor((vim.o.lines - height) / 2),
        col = math.floor((vim.o.columns - width) / 2)
      })
    end

    -- The sips estimate gets the aspect roughly right up front, but snacks
    -- computes its own render grid (DPI + terminal scale), so we snap the
    -- window to whatever it actually drew to keep the border tight.
    ---@param photo string
    local function show(photo)
      photo_size_in_cells(photo, function (width, height)
        if not win:valid() then
          return
        end

        if width and height then
          set_window_size(width, height)
        end

        Snacks.image.buf.attach(assert(win.buf, "window has no buffer"), {
          src = photo,
          on_update = vim.schedule_wrap(function (placement)
            if not win:valid() then
              return
            end

            local loc = placement:state().loc
            set_window_size(loc.width, loc.height)
          end)
        })
      end)
    end

    local timer = assert(vim.uv.new_timer(), "could not create timer")

    local tick = vim.schedule_wrap(function ()
      if not win:valid() then
        timer:stop()
        timer:close()
        return
      end

      show(random_photo())
    end)

    advance = function ()
      timer:stop()
      show(random_photo())
      timer:start(2000, 2000, tick)
    end

    show(random_photo())
    timer:start(2000, 2000, tick)
  end

  cmd.run("tanda_cli", { "clockin", "photo", "list", "-f", "valid" }, slideshow)
end, { desc = "Clockin photo slideshow" }
)
map("n", leader("bt"), function () Snacks.terminal.toggle("btop") end, { desc = "Launch btop" })
map("n", leader("l"), function () require("config.linear").toggle() end, { desc = "Launch Linear" })
