local cmd = require("utils.cmd")
local notify = require("utils.notify")
local is = require("utils.is")

---@param command   string
---@param args?     string[]
---@param on_exit?  fun(output: utils.cmd.Output)
---@param opts?     utils.cmd.Opts
local function arduino_cli(command, args, on_exit, opts)
  cmd.run("arduino-cli", vim.list_extend({ command }, args or {}), on_exit or cmd.report, opts)
end

---@class ArduinoBoard
---@field port string
---@field fqbn string
---@field name string

---@param line string
---@return ArduinoBoard?
local function parse_board_list_line(line)
  local port, _protocol, _board_type, rest = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(.*)$")
  if not port or not rest then
    return nil
  end

  local board_name, fqbn = rest:match("^(.-)%s+(%S+:%S+:%S+)")
  if not board_name or not fqbn then
    return nil
  end

  return { port = port, fqbn = fqbn, name = vim.trim(board_name) }
end

---@param data string[]
---@return ArduinoBoard[]
local function parse_boards(data)
  return vim.iter(data):skip(1):filter(is.not_empty):map(parse_board_list_line):totable()
end

---@param callback fun(boards: ArduinoBoard[])
local function fetch_board_list(callback)
  arduino_cli("board", { "list" }, function (output)
    if output.code ~= 0 then
      cmd.report(output)
      return
    end

    local boards = parse_boards(vim.split(output.stdout, "\n"))

    if is.empty(boards) then
      notify.warn("There are no boards connected!")
      return
    end

    callback(boards)
  end, { progress = "Fetching connected boards..." })
end

---@param args? string[]
---@param on_exit? fun(output: utils.cmd.Output)
local function compile(args, on_exit)
  arduino_cli("compile", args, on_exit)
end

---@param args? string[]
local function upload(args)
  arduino_cli("upload", args)
end

---@param board? ArduinoBoard
local function run(board)
  local upload_args = board and { "-p", board.port, "-b", board.fqbn } or {}
  local compile_args = board and { "-b", board.fqbn } or {}

  compile(compile_args, function (output)
    if output.code ~= 0 then
      cmd.report(output)
      return
    end

    notify.info("Compile successful, uploading...")
    upload(upload_args)
  end)
end

local function run_select()
  ---@param picker snacks.Picker
  ---@param item   snacks.picker.Item?
  local function on_select(picker, item)
    picker:close()

    if item then
      run(item.board)
    end
  end

  fetch_board_list(function (boards)
    local items = vim.tbl_map(function (board)
      return { text = board.name, board = board }
    end, boards)

    Snacks.picker.pick({
      items = items,
      format = "text",
      preview = "none",
      source = "Arduino Boards",
      confirm = on_select,
      layout = {
        preset = "vscode"
      }
    })
  end)
end

return { compile = compile, upload = upload, run = run, run_select = run_select }
