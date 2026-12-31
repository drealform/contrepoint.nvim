local transport = require("contrepoint.transport")
local config = require("contrepoint.config")

T.test("the discovery file is written whole through a rename and removed on stop", function()
  local dir = T.tmp .. "/disco"
  config.setup({ wsl = "on", wsl_discovery_dir = dir, auto_connect = false })
  local done, err = false, nil
  transport.listen_tcp(function(stream)
    stream:close()
  end, function(e)
    done, err = true, e
  end)
  T.wait(function()
    return done
  end)
  T.eq(nil, err)
  local files = vim.fn.glob(dir .. "/*", false, true)
  T.eq(1, #files, "only the final file, no .tmp left")
  T.ok(files[1]:match("%.json$"), files[1])
  local info = vim.json.decode(T.read(files[1]))
  T.eq(transport.port, info.port)
  T.ok(type(info.token) == "string" and #info.token >= 32 and info.token:match("^%x+$"), "hex token of 128 bits or more")
  T.eq(1, info.protocolVersion)
  T.eq(vim.uv.os_getpid(), info.pid)
  T.ok(info.distro ~= nil)

  transport.stop_listening()
  T.eq(0, #vim.fn.glob(dir .. "/*", false, true), "removed")
  T.ok(not transport.is_listening())
  config.setup({})
end)

T.test("a rename replaces an older discovery file of the same Neovim", function()
  local dir = T.tmp .. "/disco2"
  local f1 = transport.write_discovery(dir, { port = 1 })
  local f2 = transport.write_discovery(dir, { port = 2 })
  T.eq(f1, f2)
  T.eq(2, vim.json.decode(T.read(f2)).port)
  T.eq(1, #vim.fn.glob(dir .. "/*", false, true))
  os.remove(f2)
end)

T.test("the discovery file goes through a new temp file of its own, readable by this user alone", function()
  local dir = T.tmp .. "/disco3"
  vim.fn.mkdir(dir, "p")
  local distro = (vim.env.WSL_DISTRO_NAME or "linux"):gsub("[^%w%-_.]", "_")
  local file = string.format("%s/nvim-%s-%d.json", dir, distro, vim.uv.os_getpid())
  -- The old fixed temp name, already there (another user's file or a link): neither written through nor renamed.
  local planted = file .. ".tmp"
  local f = assert(io.open(planted, "wb"))
  f:write("planted")
  f:close()
  T.eq(file, transport.write_discovery(dir, { port = 3, token = "abc" }))
  T.eq(3, vim.json.decode(T.read(file)).port)
  T.eq("planted", T.read(planted), "the planted file is untouched")
  T.eq(2, #vim.fn.glob(dir .. "/*", false, true), "no temp file left")
  if vim.fn.has("win32") == 0 then
    T.eq(tonumber("600", 8), bit.band(vim.uv.fs_stat(file).mode, tonumber("777", 8)), "mode 0600")
  end
  os.remove(file)
  os.remove(planted)
end)

T.test("pipe paths", function()
  if vim.fn.has("win32") == 1 then
    T.eq([[\\.\pipe\ContrepointEditor]], transport.pipe_path("ContrepointEditor"))
    return
  end
  local old = vim.env.TMPDIR
  vim.env.TMPDIR = "/var/tmp/"
  T.eq("/var/tmp/CoreFxPipe_ContrepointEditor", transport.pipe_path("ContrepointEditor"))
  vim.env.TMPDIR = nil
  T.eq("/tmp/CoreFxPipe_X.editor", transport.pipe_path("X.editor"))
  vim.env.TMPDIR = old
end)

T.test("native: the plugin connects to the app's Unix socket and answers hello with reason command", function()
  if vim.fn.has("win32") == 1 then
    return
  end
  local name = "ContrepointEditorTest" .. vim.uv.os_getpid()
  local old_tmp = vim.env.TMPDIR
  vim.env.TMPDIR = T.tmp
  config.setup({ wsl = "off", pipe_name = name, auto_connect = false, start_app = false, log_level = vim.log.levels.OFF })
  local server = vim.uv.new_pipe(false)
  assert(server:bind(transport.pipe_path(name)))
  local lines, client = {}, nil
  server:listen(4, function()
    client = vim.uv.new_pipe(false)
    server:accept(client)
    client:read_start(function(_, chunk)
      if chunk then
        lines[#lines + 1] = chunk
      end
    end)
    client:write('{"jsonrpc":"2.0","id":1,"method":"editor/hello","params":{"appVersion":"9","protocolVersion":1,"appPid":1}}\n')
  end)
  local cp = require("contrepoint")
  cp.connect({ reason = "command" })
  T.wait(function()
    return table.concat(lines):find("\n") ~= nil
  end, nil, "hello answer")
  local answer = vim.json.decode(vim.split(table.concat(lines), "\n")[1])
  T.eq(1, answer.id)
  T.eq("command", answer.result.reason)
  T.eq("neovim", answer.result.hostKind)
  T.eq({ paste = "p", save = ":w", delete = "d" }, answer.result.keys)
  T.wait(function()
    return require("contrepoint.state").hello_done
  end)
  -- Already connected: a command now sends editor/attach. Decoded, not searched as text: Neovim 0.10 writes the
  -- slash escaped ("editor\/attach"), which is the same JSON.
  cp.connect({ reason = "command" })
  T.wait(function()
    for _, line in ipairs(vim.split(table.concat(lines), "\n", { trimempty = true })) do
      local ok, msg = pcall(vim.json.decode, line)
      if ok and type(msg) == "table" and msg.method == "editor/attach" then
        return true
      end
    end
    return false
  end, nil, "editor/attach")
  cp.disconnect()
  client:close()
  server:close()
  vim.env.TMPDIR = old_tmp
  config.setup({})
end)

T.test("the hint keys sent in hello: only non-empty strings, none when switched off", function()
  local host = require("contrepoint.host")
  config.setup({ keys = { save = ":update" } })
  T.eq({ paste = "p", save = ":update", delete = "d" }, host.hint_keys())
  config.setup({ keys = { paste = 5, save = "", delete = "x" } })
  T.eq({ delete = "x" }, host.hint_keys())
  config.setup({ keys = false })
  T.eq(nil, host.hint_keys())
  config.setup({})
end)

T.test("by default nothing connects at startup: only :Contrepoint connect does", function()
  T.eq(false, config.defaults.auto_connect)
  local cp = require("contrepoint")
  local connects = 0
  local real = cp.connect
  cp.connect = function()
    connects = connects + 1
  end
  cp.setup({})
  local autocmds = vim.api.nvim_get_autocmds({ group = "contrepoint", event = "VimEnter" })
  cp.connect = real
  T.eq(0, connects, "no connect from setup")
  T.eq(0, #autocmds, "no connect waiting for VimEnter")
  config.setup({})
end)

T.test("random tokens differ", function()
  local a, b = transport.random_hex(16), transport.random_hex(16)
  T.eq(32, #a)
  T.ok(a ~= b)
end)

T.test("every method of the protocol has a handler", function()
  local methods = {
    "editor/hello", "editor/getWorkspace", "editor/getOpenDocument", "editor/isOpen", "editor/getActiveEditor",
    "editor/showDocument", "editor/select", "editor/getDirtyFiles", "editor/saveAll", "editor/applyEdit",
    "editor/saveDocument", "editor/reloadFromDisk", "editor/replaceSelection", "editor/setHighlight",
    "editor/clearHighlights", "editor/setClipboard", "editor/showMessage", "editor/confirm", "editor/choose", "editor/moveToTrash",
    "editor/getDocumentSymbols", "editor/findReferences", "editor/findReferencesInFile", "editor/getProblems",
    "editor/getFileDiagnostics", "editor/findDeclarationFiles", "editor/showDiff", "editor/watchDocuments",
    "editor/reveal", "editor/openFolder", "editor/closeDocument", "editor/restartLanguageServer",
  }
  local handlers = require("contrepoint.host").handlers
  for _, m in ipairs(methods) do
    T.ok(type(handlers[m]) == "function", "no handler for " .. m)
  end
end)

T.test("trash: a modified buffer is refused and nothing is closed or deleted", function()
  local buf, path = T.file("t1.txt", "a\n")
  vim.cmd("normal! ix")
  local result
  require("contrepoint.trash").move_to_trash(path, function(ok)
    result = ok
  end)
  T.eq(false, result)
  T.ok(vim.api.nvim_buf_is_loaded(buf))
  T.ok(vim.uv.fs_stat(path) ~= nil)
end)

T.test("closeDocument: a deleted file's buffer closes unmodified only, and says why it stays", function()
  local close = require("contrepoint.host").handlers["editor/closeDocument"]
  local buf, path = T.file("close1.txt", "old\n")
  os.remove(path)
  T.ok(not pcall(close, { filePath = path }), "only the unmodified close exists")
  vim.cmd("normal! ix")
  T.eq({ closed = false, reason = "unsaved" }, close({ filePath = path, onlyIfUnmodified = true }))
  T.ok(vim.api.nvim_buf_is_loaded(buf), "a modified buffer is kept")
  vim.cmd("silent! undo")
  vim.bo[buf].modified = false
  T.eq({ closed = true }, close({ filePath = path, onlyIfUnmodified = true }))
  T.ok(not vim.api.nvim_buf_is_valid(buf), "the buffer is gone")
  T.eq({ closed = false, reason = "notOpen" }, close({ filePath = path, onlyIfUnmodified = true }))
end)

T.test("trash: a saved file goes to the trash and its buffer closes", function()
  local trash = require("contrepoint.trash")
  if not trash.tool_name() then
    io.write("     (skipped: no trash tool)\n")
    return
  end
  -- gio refuses system mounts such as /tmp: use a folder in the home directory.
  local dir = vim.fn.expand("~") .. "/.cache/contrepoint-test-" .. vim.uv.os_getpid()
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/t2.txt"
  local f = assert(io.open(path, "w"))
  f:write("a\n")
  f:close()
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  local result
  trash.move_to_trash(path, function(ok)
    result = ok
  end)
  T.wait(function()
    return result ~= nil
  end, 15000)
  vim.fn.delete(dir, "rf")
  -- the test's own file, out of the trash again (gio's layout)
  local trash_dir = vim.fn.expand("~") .. "/.local/share/Trash"
  for _, p in ipairs(vim.fn.glob(trash_dir .. "/info/t2*.trashinfo", false, true)) do
    local info = T.read(p)
    if info:find(path, 1, true) then
      vim.fn.delete(trash_dir .. "/files/" .. vim.fn.fnamemodify(p, ":t:r"))
      vim.fn.delete(p)
    end
  end
  T.eq(true, result)
  T.ok(not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf))
  T.eq(nil, vim.uv.fs_stat(path))
end)

T.test("focus: environment detection and tmux commands", function()
  local focus = require("contrepoint.focus")
  T.eq("tmux", focus.detect({ TMUX = "/tmp/tmux-0/default,1,0", TMUX_PANE = "%3", WT_SESSION = "x" }))
  T.eq("wezterm", focus.detect({ WEZTERM_PANE = "4" }))
  T.eq(nil, focus.detect({ KITTY_WINDOW_ID = "2" }), "kitty without remote control")
  T.eq("kitty", focus.detect({ KITTY_WINDOW_ID = "2", KITTY_LISTEN_ON = "unix:/tmp/k" }))
  T.eq("iterm2", focus.detect({ ITERM_SESSION_ID = "w0t1p0:ABC" }))
  T.eq("windows-terminal", focus.detect({ WT_SESSION = "x" }))
  local plan = focus.plan("tmux", { TMUX_PANE = "%3" })
  T.eq({ "tmux", "select-window", "-t", "%3" }, plan[1].cmd)
  T.eq({ "tmux", "select-pane", "-t", "%3" }, plan[2].cmd)
  T.eq("ABC", focus.plan("iterm2", { ITERM_SESSION_ID = "w0t1p0:ABC" })[1].cmd[#focus.plan("iterm2", { ITERM_SESSION_ID = "w0t1p0:ABC" })[1].cmd])
end)

T.test("title marker is appended and removed", function()
  local focus = require("contrepoint.focus")
  config.setup({ auto_connect = false })
  vim.o.titlestring = "my %t"
  focus.set_title("[Contrepoint:app]")
  T.eq("my %t [Contrepoint:app]", vim.o.titlestring)
  T.ok(vim.o.title)
  focus.clear_title()
  T.eq("my %t", vim.o.titlestring)
  vim.o.titlestring = ""
end)

T.test("launcher: newest version first, the Godot app before the WPF one", function()
  local base = T.tmp .. "/lad"
  for _, p in ipairs({
    "/Contrepoint/default/app/1.0.2/Contrepoint.Wpf.exe",
    "/Contrepoint/default/app/1.0.10/Contrepoint.Wpf.exe",
    "/Contrepoint/default/app/1.0.10/Contrepoint.Godot.exe",
    "/Contrepoint/default/app/1.0.9/Contrepoint.Godot.exe",
  }) do
    vim.fn.mkdir(vim.fs.dirname(base .. p), "p")
    io.open(base .. p, "w"):close()
  end
  local c = require("contrepoint.launcher").candidates(base)
  T.eq(4, #c)
  T.ok(c[1]:find("1.0.10/Contrepoint.Godot.exe", 1, true), c[1])
  T.ok(c[2]:find("1.0.10/Contrepoint.Wpf.exe", 1, true), c[2])
  T.ok(c[3]:find("1.0.9/", 1, true), c[3])
end)

T.test("every module loads", function()
  for _, m in ipairs({ "contrepoint", "contrepoint.config", "contrepoint.rpc", "contrepoint.transport",
    "contrepoint.host", "contrepoint.text", "contrepoint.events", "contrepoint.lsp", "contrepoint.diagnostics",
    "contrepoint.highlight", "contrepoint.ui", "contrepoint.trash", "contrepoint.focus", "contrepoint.launcher", "contrepoint.install",
    "contrepoint.health", "contrepoint.log", "contrepoint.paths", "contrepoint.state" }) do
    T.ok(pcall(require, m), m)
  end
end)
