local config = require("contrepoint.config")
local transport = require("contrepoint.transport")
local ui = require("contrepoint.ui")
local log = require("contrepoint.log")

--- Writes a file without opening it; returns its path.
local function write(name, content)
  local path = T.tmp .. "/" .. name
  local f = assert(io.open(path, "wb"))
  f:write(content or "")
  f:close()
  return path
end

T.test("showDiff: a name with a scheme is refused, so term:// runs nothing", function()
  local probe = T.tmp .. "/diff_probe"
  local right = write("right.txt", "b\n")
  local tabs = #vim.api.nvim_list_tabpages()
  for _, left in ipairs({ "term://touch " .. probe, "scp://host/x", "http://example.com/x" }) do
    local ok, err = pcall(ui.show_diff, left, right, "t", "a", "b")
    T.ok(not ok, "refused: " .. left)
    T.ok(tostring(err):find("not a file path", 1, true), tostring(err))
  end
  T.ok(not pcall(ui.show_diff, right, "term://touch " .. probe, "t", "a", "b"))
  T.eq(tabs, #vim.api.nvim_list_tabpages(), "no tab page opened")
  T.eq(nil, vim.uv.fs_stat(probe), "no command ran")
end)

T.test("showDiff: two files open side by side", function()
  local tab = ui.show_diff(write("diff_left.txt", "a\n"), write("diff_right.txt", "b\n"), "t", "a", "b")
  T.eq(2, #vim.api.nvim_tabpage_list_wins(tab))
  vim.cmd("tabclose")
end)

T.test("native: only a socket of this user's is connected to", function()
  if vim.fn.has("win32") == 1 then
    T.eq(nil, transport.socket_refusal("\\\\.\\pipe\\x"))
    return
  end
  T.eq(nil, transport.socket_refusal(T.tmp .. "/nothing_here"))
  local plain = write("not_a_socket", "x")
  T.ok((transport.socket_refusal(plain) or ""):find("is not a socket", 1, true))
  local link = T.tmp .. "/socket_link"
  vim.uv.fs_symlink(plain, link)
  T.ok((transport.socket_refusal(link) or ""):find("is not a socket", 1, true), "a link is not followed")

  local path = T.tmp .. "/own.sock"
  local server = vim.uv.new_pipe(false)
  assert(server:bind(path))
  T.eq(nil, transport.socket_refusal(path))
  server:close()

  -- Something that is not the app's socket where the app's would be: no connection is tried.
  local old_tmp = vim.env.TMPDIR
  vim.env.TMPDIR = T.tmp
  write("CoreFxPipe_SquatTest", "x")
  local err
  transport.connect_pipe("SquatTest", function(e)
    err = e or "connected"
  end)
  T.wait(function()
    return err ~= nil
  end, 3000, "connect result")
  vim.env.TMPDIR = old_tmp
  T.ok(err:find("is not a socket", 1, true), err)
end)

T.test("wsl: a discovery folder that cannot be made stops listening, so the next try starts over", function()
  local blocker = write("discovery_blocker", "x")
  config.setup({ wsl = "on", wsl_discovery_dir = blocker .. "/sub", log_level = vim.log.levels.OFF })
  local result
  transport.listen_tcp(function() end, function(err)
    result = err or "ok"
  end)
  T.wait(function()
    return result ~= nil
  end, 3000, "listen result")
  local listening, port = transport.is_listening(), transport.port
  transport.stop_listening()
  config.setup({})
  T.ok(result ~= "ok", "the failure is reported")
  T.ok(not listening, "the listener is closed")
  T.eq(nil, port)
end)

T.test("wsl: a listener stopped and started again is not ended by the first one's late discovery answer", function()
  config.setup({ wsl = "on", log_level = vim.log.levels.OFF })
  local real = transport.resolve_discovery_dir
  local answers = {}
  transport.resolve_discovery_dir = function(cb)
    answers[#answers + 1] = cb -- %LOCALAPPDATA% is asked for; the answer comes later
  end
  local ok, err = pcall(function()
    transport.listen_tcp(function() end, function() end)
    transport.stop_listening()
    local second
    transport.listen_tcp(function() end, function(e)
      second = e or "ok"
    end)
    local port = transport.port
    answers[1](nil, "cmd.exe failed") -- the first listener's late answer, a failure
    T.ok(transport.is_listening(), "the second listener still listens")
    T.eq(port, transport.port)
    T.eq(nil, second, "the second one waits for its own answer")
  end)
  transport.resolve_discovery_dir = real
  transport.stop_listening()
  config.setup({})
  assert(ok, err)
end)

T.test("log: an entry of several lines, such as a traceback, shows as several lines", function()
  config.setup({ log_level = vim.log.levels.OFF })
  log.error("handler failed:\n  stack traceback:\n\tsomewhere")
  config.setup({})
  log.show()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  vim.cmd("close")
  T.ok(vim.tbl_contains(lines, "  stack traceback:"), vim.inspect(lines))
end)

T.test("a path with a line break is refused as invalid params, and the Ex line after it never runs", function()
  local host = require("contrepoint.host")
  local open = require("contrepoint.open")
  local rpc = require("contrepoint.rpc")
  local probe = T.tmp .. "/newline_probe"
  -- Ex: the line after the break would write the probe file (a `!` line would run a shell command the same way).
  local evil = T.tmp .. "/x.txt\ncall writefile([], " .. vim.fn.string(probe) .. ")"
  local bufs = #vim.api.nvim_list_bufs()
  local cases = {
    { "editor/showDocument", { filePath = evil } },
    { "editor/select", { filePath = evil, range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } } } },
    { "editor/showDiff", { leftPath = evil, rightPath = write("nl_right.txt", "b\n") } },
    { "editor/showDiff", { leftPath = write("nl_left.txt", "a\n"), rightPath = evil } },
    { "editor/openFolder", { path = T.tmp .. "\n!echo pwned" } },
  }
  for _, case in ipairs(cases) do
    local ok, err = pcall(host.handlers[case[1]], case[2], function()
      error(case[1] .. " answered")
    end)
    T.ok(not ok, case[1] .. " refused")
    T.eq(rpc.INVALID_PARAMS, type(err) == "table" and err.code or err, case[1])
  end
  -- The open itself refuses it too, whoever calls it.
  for _, cmd in ipairs({ "edit", "split" }) do
    local ok, err = pcall(open.edit, cmd, evil)
    T.ok(not ok, cmd .. " refused")
    T.ok(tostring(err):find("not a file path", 1, true), tostring(err))
  end
  vim.wait(50)
  T.eq(nil, vim.uv.fs_stat(probe), "the line after the break did not run")
  T.eq(bufs, #vim.api.nvim_list_bufs(), "no buffer was made")
end)

T.test("a URI (term://) or a path starting with + is refused; a Windows drive path is not", function()
  local host = require("contrepoint.host")
  local open = require("contrepoint.open")
  local rpc = require("contrepoint.rpc")
  local probe = T.tmp .. "/uri_probe"
  local bufs = #vim.api.nvim_list_bufs()
  local range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }
  for _, evil in ipairs({ "term://echo pwned", "Term+x.y-z://cmd", "+call writefile([], " .. vim.fn.string(probe) .. ")" }) do
    local cases = {
      { "editor/showDocument", { filePath = evil } },
      { "editor/select", { filePath = evil, range = range } },
      { "editor/showDiff", { leftPath = evil, rightPath = write("uri_right.txt", "b\n") } },
      { "editor/showDiff", { leftPath = write("uri_left.txt", "a\n"), rightPath = evil } },
      { "editor/openFolder", { path = evil } },
    }
    for _, case in ipairs(cases) do
      local ok, err = pcall(host.handlers[case[1]], case[2], function()
        error(case[1] .. " answered")
      end)
      T.ok(not ok, case[1] .. " refused " .. evil)
      T.eq(rpc.INVALID_PARAMS, type(err) == "table" and err.code or err, case[1] .. " " .. evil)
    end
    for _, cmd in ipairs({ "edit", "split" }) do
      local ok, err = pcall(open.edit, cmd, evil)
      T.ok(not ok, cmd .. " refused " .. evil)
      T.ok(tostring(err):find("not a file path", 1, true), tostring(err))
    end
  end
  vim.wait(50)
  T.eq(nil, vim.uv.fs_stat(probe), "the + command did not run")
  T.eq(bufs, #vim.api.nvim_list_bufs(), "no buffer was made")
  -- A drive letter's colon has no "//" after it: such a path is opened (here a file that does not exist yet).
  for _, path in ipairs({ "C:/contrepoint-no-such/x.txt", "C:\\contrepoint-no-such\\y.txt" }) do
    local ok, err = pcall(open.edit, "edit", path)
    T.ok(ok, path .. ": " .. tostring(err))
  end
  vim.cmd("silent! %bwipeout!")
end)

T.test("editor/openFolder: a relative path or - is refused and Neovim's folder stays", function()
  local host = require("contrepoint.host")
  local rpc = require("contrepoint.rpc")
  local before = vim.fn.getcwd()
  vim.fn.mkdir(T.tmp .. "/rel_sub", "p")
  vim.fn.chdir(T.tmp)
  local here = vim.fn.getcwd()
  for _, path in ipairs({ "-", "rel_sub", "./rel_sub", ".." }) do
    local ok, err = pcall(host.handlers["editor/openFolder"], { path = path }, function()
      error("answered for " .. path)
    end)
    T.ok(not ok, path .. " refused")
    T.eq(rpc.INVALID_PARAMS, type(err) == "table" and err.code or err, path)
  end
  vim.wait(50)
  T.eq(here, vim.fn.getcwd(), "no :cd ran")
  vim.fn.chdir(before)
end)

T.test("a path with %, #, a blank and a backtick opens that very file", function()
  local host = require("contrepoint.host")
  local paths = require("contrepoint.paths")
  vim.cmd("silent! %bwipeout!")
  -- An alternate file, so an expanded `#` would name another buffer.
  T.file("alt_other.txt", "other\n")
  for _, name in ipairs({ "pct%hash#.txt", "a b%#.txt", "tick`x`.txt" }) do
    local path = write(name, "literal\n")
    local doc = host.handlers["editor/showDocument"]({ filePath = path })
    T.eq(paths.key(path), paths.key(vim.api.nvim_buf_get_name(0)), name)
    T.eq("literal\n", doc.text, name)
  end
  -- A diff opens the same way (:edit, then :vsplit).
  local left, right = write("diff%#left.txt", "a\n"), write("diff %#right.txt", "b\n")
  host.handlers["editor/showDiff"]({ leftPath = left, rightPath = right })
  local names = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    names[#names + 1] = paths.key(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win)))
  end
  table.sort(names)
  local want = { paths.key(left), paths.key(right) }
  table.sort(want)
  T.eq(want, names)
  vim.cmd("tabclose")
end)

T.test("editor/openFolder: a folder with % and # in its name is :cd'ed into as it is", function()
  local host = require("contrepoint.host")
  local paths = require("contrepoint.paths")
  local folder = T.tmp .. "/dir%#x"
  vim.fn.mkdir(folder, "p")
  local before = vim.fn.getcwd()
  local answered
  host.handlers["editor/openFolder"]({ path = folder }, function(v)
    answered = v
  end)
  T.eq(true, answered)
  local ok = vim.wait(1000, function()
    return paths.key(vim.fn.getcwd()) == paths.key(folder)
  end, 10)
  vim.fn.chdir(before)
  T.ok(ok, "Neovim is in the folder")
end)

T.test("wsl: a second listen while the discovery folder is asked for is ready only once the file is written", function()
  config.setup({ wsl = "on", log_level = vim.log.levels.OFF })
  local real = transport.resolve_discovery_dir
  local answer
  transport.resolve_discovery_dir = function(cb)
    answer = cb
  end
  local dir = T.tmp .. "/discovery_wait"
  local ok, err = pcall(function()
    local first, second
    transport.listen_tcp(function() end, function(e)
      first = e or "ok"
    end)
    transport.listen_tcp(function() end, function(e)
      second = e or "ok"
    end)
    T.eq(nil, second, "not ready before the discovery file")
    answer(dir)
    T.eq("ok", first)
    T.eq("ok", second)
    T.ok(transport.discovery_file ~= nil and vim.uv.fs_stat(transport.discovery_file) ~= nil, "the file exists")
  end)
  transport.resolve_discovery_dir = real
  transport.stop_listening()
  config.setup({})
  assert(ok, err)
end)

T.test("a URI or a + after leading blanks is refused as well", function()
  local host = require("contrepoint.host")
  local open = require("contrepoint.open")
  local rpc = require("contrepoint.rpc")
  local probe = T.tmp .. "/blank_probe"
  local bufs = #vim.api.nvim_list_bufs()
  local tabs = #vim.api.nvim_list_tabpages()
  local range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }
  local right = write("blank_right.txt", "b\n")
  for _, evil in ipairs({ " term://x", " +echo", "  +call writefile([], " .. vim.fn.string(probe) .. ")" }) do
    local cases = {
      { "editor/showDocument", { filePath = evil } },
      { "editor/select", { filePath = evil, range = range } },
      { "editor/showDiff", { leftPath = evil, rightPath = right } },
      { "editor/openFolder", { path = evil } },
    }
    for _, case in ipairs(cases) do
      local ok, err = pcall(host.handlers[case[1]], case[2], function()
        error(case[1] .. " answered")
      end)
      T.ok(not ok, case[1] .. " refused " .. evil)
      T.eq(rpc.INVALID_PARAMS, type(err) == "table" and err.code or err, case[1] .. " " .. evil)
    end
    local ok, err = pcall(open.edit, "edit", evil)
    T.ok(not ok and tostring(err):find("not a file path", 1, true), "open.edit " .. evil .. ": " .. tostring(err))
    ok, err = pcall(ui.show_diff, evil, right, "t", "a", "b")
    T.ok(not ok and tostring(err):find("not a file path", 1, true), "show_diff " .. evil .. ": " .. tostring(err))
  end
  vim.wait(50)
  T.eq(nil, vim.uv.fs_stat(probe), "the + command did not run")
  T.eq(bufs, #vim.api.nvim_list_bufs(), "no buffer was made")
  T.eq(tabs, #vim.api.nvim_list_tabpages(), "no tab page opened")
end)

T.test("wsl: a discovery file whose content cannot be encoded leaves no temp file behind", function()
  local dir = T.tmp .. "/discovery_unencodable"
  vim.fn.mkdir(dir, "p")
  local ok, file, err = pcall(transport.write_discovery, dir, { port = 1, bad = function() end })
  T.ok(ok and file == nil and err ~= nil, "a failure is returned: " .. tostring(file) .. " " .. tostring(err))
  T.eq({}, vim.fn.readdir(dir))
end)
