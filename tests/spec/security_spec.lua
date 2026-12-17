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
