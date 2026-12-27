local host = require("contrepoint.host")

local select = host.handlers["editor/select"]

local function range(sl, sc, el, ec)
  return { start = { line = sl, character = sc }, ["end"] = { line = el, character = ec } }
end

--- The Visual mode now and the selected text, yanked into register z (which ends Visual mode).
local function selected()
  local mode = vim.fn.mode()
  vim.cmd('normal! "zy')
  return mode, vim.fn.getreg("z"), vim.fn.getregtype("z")
end

local function leave_visual()
  if vim.fn.mode() ~= "n" then
    vim.cmd("normal! \27")
  end
end

T.test("select is character-wise even after a line-wise Visual selection", function()
  local _, path = T.file("sel1.txt", "first line\nsecond line\nthird\n")
  vim.cmd("normal! ggVj\27")
  T.eq("V", vim.fn.visualmode(), "the last Visual mode is line-wise")
  select({ filePath = path, range = range(0, 6, 1, 6) })
  local mode, txt, regtype = selected()
  T.eq("v", mode)
  T.eq("v", vim.fn.visualmode())
  T.eq("line\nsecond", txt)
  T.eq("v", regtype)
end)

T.test("select is character-wise after a block-wise Visual selection, multi-byte text included", function()
  local _, path = T.file("sel2.txt", "aé😀b\nxyz\n")
  vim.cmd("normal! gg\22j\27")
  T.eq("\22", vim.fn.visualmode())
  -- UTF-16: a=0, é=1, the emoji 2-3, b=4
  select({ filePath = path, range = range(0, 1, 0, 4) })
  local mode, txt = selected()
  T.eq("v", mode)
  T.eq("é😀", txt)
  select({ filePath = path, range = range(0, 2, 0, 5) })
  mode, txt = selected()
  T.eq("😀b", txt)
  leave_visual()
end)

T.test("select with a range ending at column 0 of the next line stops at the end of the line before", function()
  local _, path = T.file("sel3.txt", "abc\ndef\n")
  select({ filePath = path, range = range(0, 1, 1, 0) })
  local mode, txt = selected()
  T.eq("v", mode)
  T.eq("bc", txt)
end)

T.test("select with 'selection' exclusive puts the cursor on the end itself", function()
  local _, path = T.file("sel4.txt", "aé😀b\ndef\n")
  local old = vim.o.selection
  vim.o.selection = "exclusive"
  local ok, err = pcall(function()
    select({ filePath = path, range = range(0, 1, 0, 4) })
    local mode, txt = selected()
    T.eq("v", mode)
    T.eq("é😀", txt)
    -- to the end of the line
    select({ filePath = path, range = range(0, 2, 0, 5) })
    _, txt = selected()
    T.eq("😀b", txt)
    -- column 0 of the next line: the line ending is selected too
    select({ filePath = path, range = range(0, 4, 1, 0) })
    _, txt = selected()
    T.eq("b\n", txt)
  end)
  vim.o.selection = old
  leave_visual()
  T.ok(ok, err)
end)

T.test("select of an empty range only moves the cursor", function()
  local buf, path = T.file("sel5.txt", "abc\ndef\n")
  select({ filePath = path, range = range(1, 2, 1, 2) })
  T.eq("n", vim.fn.mode())
  T.eq({ 2, 2 }, vim.api.nvim_win_get_cursor(0))
  T.eq(buf, vim.api.nvim_get_current_buf())
end)

T.test("a block-wise Visual selection is no selection: replaceSelection inserts at the cursor, nothing between rows goes", function()
  local buf = T.file("block.txt", "abcd\nefgh\nijkl\n")
  vim.cmd("normal! gg0l\22jl")
  T.eq("\22", vim.fn.mode())
  T.eq("", host.handlers["editor/getActiveEditor"]().selectedText)
  T.eq(true, host.handlers["editor/replaceSelection"]({ text = "X" }))
  T.eq("n", vim.fn.mode(), "out of Visual mode")
  T.eq({ "abcd", "efXgh", "ijkl" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
end)

T.test("with 'selection' exclusive the character under the cursor is not part of the selection", function()
  local old = vim.o.selection
  vim.o.selection = "exclusive"
  local ok, err = pcall(function()
    local buf = T.file("excl.txt", "abcdef\n")
    vim.cmd("normal! 0lv3l")
    T.eq("bcd", host.handlers["editor/getActiveEditor"]().selectedText)
    T.eq(true, host.handlers["editor/replaceSelection"]({ text = "X" }))
    T.eq({ "aXef" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    -- Selected backwards: the end in the text is still the excluded one.
    buf = T.file("excl2.txt", "abcdef\n")
    vim.cmd("normal! 04lv3h")
    T.eq("bcd", host.handlers["editor/getActiveEditor"]().selectedText)
  end)
  vim.o.selection = old
  leave_visual()
  T.ok(ok, err)
end)

--- Runs fn with a terminal as the current window and the code window beside it.
local function in_terminal(fn)
  local code = vim.api.nvim_get_current_win()
  vim.cmd("botright vnew")
  local term, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  vim.api.nvim_open_term(buf, {})
  local ok, err = pcall(fn, term, code)
  pcall(vim.cmd, "only")
  pcall(vim.api.nvim_buf_delete, buf, { force = true })
  T.ok(ok, err)
end

T.test("keepFocus shows the file and moves its cursor, and the terminal stays the current window", function()
  local show = host.handlers["editor/showDocument"]
  local _, first = T.file("keep1.txt", "one\ntwo\nthree\n")
  local _, second = T.file("keep2.txt", "a\nb\nc\n")
  in_terminal(function(term, code)
    require("contrepoint.events").last_file_win = code -- its autocommands are not set up here
    -- A file shown nowhere opens in the code window, not over the terminal.
    T.eq("one\ntwo\nthree\n", show({ filePath = first, keepFocus = true }).text)
    T.eq(term, vim.api.nvim_get_current_win())
    T.eq("terminal", vim.bo[vim.api.nvim_win_get_buf(term)].buftype)
    T.ok(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(code)):find("keep1.txt", 1, true), "in the code window")
    select({ filePath = first, range = range(2, 1, 2, 1), keepFocus = true })
    T.eq(term, vim.api.nvim_get_current_win())
    T.eq({ 3, 1 }, vim.api.nvim_win_get_cursor(code))
    -- Without it (Arm & Locate) the code takes the keyboard.
    show({ filePath = second })
    T.eq(code, vim.api.nvim_get_current_win())
  end)
end)

T.test("editor/showApp gives the app's terminal the keyboard, and does nothing when the app runs elsewhere", function()
  local launcher = require("contrepoint.launcher")
  local real, shown = launcher.show_terminal, 0
  launcher.show_terminal = function()
    shown = shown + 1
    return true
  end
  local ok, err = pcall(host.notifications["editor/showApp"], {})
  launcher.show_terminal = real
  T.ok(ok, err)
  T.eq(1, shown)
  local win = vim.api.nvim_get_current_win()
  host.notifications["editor/showApp"]({}) -- no terminal was started here
  T.eq(win, vim.api.nvim_get_current_win())
end)

T.test("focus shows the app's terminal too: the app in it cannot come forward itself", function()
  local launcher, state = require("contrepoint.launcher"), require("contrepoint.state")
  local real = { launcher.show_terminal, state.connected, state.notify, state.hello_done }
  local seen = {}
  launcher.show_terminal = function()
    seen[#seen + 1] = "terminal"
    return true
  end
  state.connected = function()
    return true
  end
  state.notify = function(method)
    seen[#seen + 1] = method
  end
  state.hello_done = true
  local ok, err = pcall(require("contrepoint").focus_app)
  launcher.show_terminal, state.connected, state.notify, state.hello_done = real[1], real[2], real[3], real[4]
  T.ok(ok, err)
  T.eq({ "window/focusBrain", "terminal" }, seen)
end)

T.test("keepFocus with no code window splits beside the terminal, and outside a terminal changes nothing", function()
  local show = host.handlers["editor/showDocument"]
  local _, path = T.file("keep3.txt", "one\n")
  in_terminal(function(term)
    vim.cmd("only")
    show({ filePath = path, keepFocus = true })
    T.eq(term, vim.api.nvim_get_current_win())
    T.eq(2, #vim.api.nvim_tabpage_list_wins(0))
    T.eq("terminal", vim.bo[vim.api.nvim_win_get_buf(term)].buftype)
  end)
  local _, other = T.file("keep4.txt", "two\n")
  vim.cmd("vnew")
  show({ filePath = other, keepFocus = true })
  T.ok(vim.api.nvim_buf_get_name(0):find("keep4.txt", 1, true), "the file is current")
  vim.cmd("only")
end)
