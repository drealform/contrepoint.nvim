local notice = require("contrepoint.notice")
local ui = require("contrepoint.ui")
local log = require("contrepoint.log")

T.test("fit: one line, cut with an ellipsis to the width, wide characters counted by cells", function()
  T.eq("a b c", notice.fit("a\n  b\r\nc", 40))
  T.eq("short", notice.fit("short", 40))
  local cut = notice.fit(string.rep("x", 50), 20)
  T.eq(20, vim.fn.strdisplaywidth(cut))
  T.eq("…", vim.fn.strcharpart(cut, vim.fn.strchars(cut) - 1))
  local wide = notice.fit(string.rep("界", 30), 21) -- two cells each
  T.ok(vim.fn.strdisplaywidth(wide) <= 21, wide)
end)

T.test("an app message answers at once, never through the prompting vim.notify, and keeps the whole text in the log", function()
  local real = vim.notify
  local notified = 0
  -- Taken for the built-in: notice compares with the vim.notify it saw first, so a stub put in place now is a
  -- replacement; here the built-in path is what is checked, so the stub stands in only to count calls.
  vim.notify = function()
    notified = notified + 1
  end
  local echoed
  local real_echo = vim.api.nvim_echo
  vim.api.nvim_echo = function(chunks)
    echoed = chunks[1][1]
  end
  local real_builtin = notice.builtin
  notice.builtin = function()
    return true
  end
  local long = "Anchor matches 3 places inside 'Calculator'; selected the first, at Line 4. " .. string.rep("Please verify selection before pasting. ", 10)
  ui.show_message(long, true)
  T.eq(nil, echoed) -- shown on the next turn of the event loop, after the answer
  T.wait(function()
    return echoed ~= nil
  end, 1000, "echo")
  notice.builtin = real_builtin
  vim.api.nvim_echo = real_echo
  vim.notify = real
  T.eq(0, notified)
  T.ok(vim.fn.strdisplaywidth(echoed) < vim.o.columns, echoed)
  T.ok(log.lines[#log.lines]:find("Please verify selection before pasting. Please verify", 1, true) ~= nil, "the whole text is in the log")
end)

T.test("an app message that names Contrepoint already is not prefixed twice", function()
  local real_echo, real_builtin = vim.api.nvim_echo, notice.builtin
  local echoed = {}
  vim.api.nvim_echo = function(chunks)
    echoed[#echoed + 1] = chunks[1][1]
  end
  notice.builtin = function()
    return true
  end
  ui.show_message("Contrepoint: Anchor matches 3 places", true)
  ui.show_message("Applied.", false)
  T.wait(function()
    return #echoed == 2
  end, 1000, "both echoes")
  notice.builtin, vim.api.nvim_echo = real_builtin, real_echo
  T.eq("Contrepoint: Anchor matches 3 places", echoed[1])
  T.eq("Contrepoint: Applied.", echoed[2])
end)

T.test("the diff view refuses a path with a control character", function()
  local ok, err = pcall(ui.show_diff, T.tmp .. "/a.txt\n!echo", T.tmp .. "/b.txt", "t", "l", "r")
  T.ok(not ok, "refused")
  T.ok(tostring(err):find("not a file path", 1, true) ~= nil, tostring(err))
end)

T.test("an app message keeps a Visual selection", function()
  T.file("sel.txt", "one two three\n")
  vim.api.nvim_win_set_cursor(0, { 1, 4 })
  vim.cmd("normal! v")
  vim.api.nvim_win_set_cursor(0, { 1, 6 })
  ui.show_message("Contrepoint: " .. string.rep("long message ", 30), true)
  vim.wait(50)
  T.eq("v", vim.fn.mode())
  vim.cmd("normal! \27")
end)
