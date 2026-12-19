-- How the plugin reaches the app.
--   Native: the app serves a named pipe (a Unix socket on Linux and macOS); the plugin connects.
--   WSL: the plugin listens on 127.0.0.1 and writes a discovery file under the Windows user's %LOCALAPPDATA%; the
--        Windows app connects and authenticates with the token from that file.
local config = require("contrepoint.config")
local log = require("contrepoint.log")
local bit = require("bit")

local M = {}

M.PROTOCOL_VERSION = 1

-- ---------------------------------------------------------------------------------------------------------------
-- Native pipe
-- ---------------------------------------------------------------------------------------------------------------

function M.pipe_path(name)
  name = name or config.options.pipe_name
  if config.is_windows() then
    return "\\\\.\\pipe\\" .. name
  end
  local tmp = vim.env.TMPDIR
  if tmp == nil or tmp == "" then
    tmp = "/tmp"
  end
  tmp = tmp:gsub("/+$", "")
  return tmp .. "/CoreFxPipe_" .. name
end

--- True when the pipe may be there (always true on Windows, where only a connect tells).
function M.pipe_exists(name)
  if config.is_windows() then
    return true
  end
  return vim.uv.fs_stat(M.pipe_path(name)) ~= nil
end

--- Why the socket at `path` is not the app's own, or nil when it may be. In a shared /tmp anyone can create
--- /tmp/CoreFxPipe_<name> first, and whatever serves it gets the editor's requests: only a socket of this user's is
--- used. On Windows the app's hello carries the token of its token file instead (M.pipe_token_file).
function M.socket_refusal(path)
  if config.is_windows() then
    return nil
  end
  local stat = vim.uv.fs_lstat(path)
  if not stat then
    return nil -- nothing there: connecting fails on its own
  end
  if stat.type ~= "socket" then
    return path .. " is not a socket"
  end
  if stat.uid ~= vim.uv.getuid() then
    return path .. " belongs to another user"
  end
  return nil
end

-- ---------------------------------------------------------------------------------------------------------------
-- Windows: the app's pipe token
-- ---------------------------------------------------------------------------------------------------------------
-- Another local user could create the pipe's name before the app does; a plugin that connected to it would serve that
-- user's program the workspace. Once the app has claimed its editor pipe it writes a fresh token to a file only the user,
-- SYSTEM and Administrators can read, and sends it in editor/hello as pipeToken. Nothing is answered before a hello that
-- carries the file's token. No file, one that cannot be read, or no %LOCALAPPDATA%: nothing is answered at all (an app
-- older than the plugin, or none started for this profile); the user is told once, and the pipe is tried again.

--- What the plugin tells its user, once, when it does not answer the pipe for want of a token (EditorPipeToken).
M.UPDATE_OR_RESTART = "the Contrepoint app on the editor pipe is older than this plugin, or was not started for this profile: update or restart the Contrepoint app"

--- The token file of the pipe `name`: <pipe_token_dir>\<name>.token, pipe_token_dir being %LOCALAPPDATA%\Contrepoint\pipe
--- unless set (an isolated app: <profile root>\Contrepoint\pipe). Nil when %LOCALAPPDATA% is unknown.
function M.pipe_token_file(name)
  name = name or config.options.pipe_name
  local dir = config.options.pipe_token_dir
  if dir == nil or dir == "" then
    local lad = vim.env.LOCALAPPDATA
    if lad == nil or lad == "" then
      return nil
    end
    dir = lad .. "\\Contrepoint\\pipe"
  end
  return (dir:gsub("[/\\]+$", "")) .. "\\" .. name .. ".token"
end

--- What the token file says for one connection (read again each time: the app writes a new token at each start):
--- "token", token; "missing", why (no file: an app older than the plugin, or none started for this profile); or
--- "unreadable", why (any other error, or %LOCALAPPDATA% unknown). Only "token" lets the pipe be answered. Opened once
--- through libuv, which shares delete (the app's rename over the file is not held up) and names the error.
function M.read_pipe_token(file)
  if not file then
    return "unreadable", "%LOCALAPPDATA% is not set, so the app's token file is not known"
  end
  local fd, err, err_name = vim.uv.fs_open(file, "r", 0)
  if not fd then
    if err_name == "ENOENT" or err_name == "ENOTDIR" then
      return "missing", "there is no token file '" .. file .. "'"
    end
    return "unreadable", "the token file '" .. file .. "' cannot be read (" .. tostring(err) .. ")"
  end
  -- A token is 64 characters: a bigger file is not the app's and is read no further.
  local content, rerr = vim.uv.fs_read(fd, 4096, 0)
  vim.uv.fs_close(fd)
  if not content then
    return "unreadable", "the token file '" .. file .. "' cannot be read (" .. tostring(rerr) .. ")"
  end
  return "token", (content:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- True when the hello's `given` token is `expected`, every byte compared whatever differs first; an empty expected
--- token matches nothing.
function M.token_matches(expected, given)
  if type(expected) ~= "string" or type(given) ~= "string" or #expected == 0 or #expected ~= #given then
    return false
  end
  local diff = 0
  for i = 1, #expected do
    diff = bit.bor(diff, bit.bxor(expected:byte(i), given:byte(i)))
  end
  return diff == 0
end

-- The last refusal logged for the pipe's token: logged once, not on every retry.
local last_token_refusal = nil
-- The user was told the app is too old: once until a connection passes.
local told_app_too_old = false
-- The refusal the last attempt met, and when it was first met (ms): quiet until it lasts M.TOKEN_REFUSAL_GRACE_MS.
local pending_refusal = nil

--- How long a refusal for the pipe's token stays quiet, in ms: logged and told only when attempts meet it again this
--- long after the first (the reconnect timer's next try, 2 s later, does). On Windows the plugin can connect to the
--- app's pipe before the app has written its token, and read the old token or none; its next try is answered.
M.TOKEN_REFUSAL_GRACE_MS = 1500

--- A connection refused for the pipe's token (`why`). Quiet the first time, and while attempts meet it for less than
--- M.TOKEN_REFUSAL_GRACE_MS; then logged once until it changes or a connection passes, and `app_too_old` (no token file,
--- one that cannot be read, a hello without a token) has the user hear M.UPDATE_OR_RESTART once.
function M.token_refused(why, app_too_old)
  local line = app_too_old and ("Not answering the pipe: " .. why .. ".")
    or ("Not connecting to the pipe: " .. why .. "; it may be another user's program.")
  local now = vim.uv.hrtime() / 1e6
  if pending_refusal == nil or pending_refusal.line ~= line then
    pending_refusal = { line = line, since = now }
    return
  end
  if now - pending_refusal.since < M.TOKEN_REFUSAL_GRACE_MS then
    return
  end
  if line ~= last_token_refusal then
    log.warn("%s", line)
  end
  last_token_refusal = line
  if app_too_old and not told_app_too_old then
    told_app_too_old = true
    require("contrepoint.notice").show("Contrepoint: " .. M.UPDATE_OR_RESTART, vim.log.levels.WARN)
  end
end

--- A hello carried the pipe's token: the next refusal is logged and told again (after its grace time).
function M.token_accepted()
  pending_refusal = nil
  last_token_refusal = nil
  told_app_too_old = false
end

--- An attempt that met no refusal for the token (no pipe, or it did not connect): the next refusal starts quiet again.
function M.token_not_refused()
  pending_refusal = nil
end

--- Connects to the app's pipe; `cb(err, pipe, pipe_token)` runs on the main loop. On Windows `pipe_token` is the token
--- of the app's token file, read once connected: the connection answers nothing before a hello that carries it
--- (rpc.lua). Without one the pipe is closed unanswered (`err`). Elsewhere `pipe_token` is nil.
function M.connect_pipe(name, cb)
  local path = M.pipe_path(name)
  local refusal = M.socket_refusal(path)
  if refusal then
    log.warn("Not connecting: %s.", refusal)
    vim.schedule(function()
      cb(refusal)
    end)
    return
  end
  local pipe = vim.uv.new_pipe(false)
  if not pipe then
    cb("could not create a pipe handle")
    return
  end
  local ok, err = pcall(pipe.connect, pipe, path, function(cerr)
    vim.schedule(function()
      if cerr then
        if not pipe:is_closing() then
          pipe:close()
        end
        M.token_not_refused()
        cb(cerr)
        return
      end
      local token = nil
      if config.is_windows() then
        local kind, value = M.read_pipe_token(M.pipe_token_file(name))
        if kind ~= "token" then
          if not pipe:is_closing() then
            pipe:close()
          end
          M.token_refused(value, true)
          cb(value)
          return
        end
        token = value
      end
      cb(nil, pipe, token)
    end)
  end)
  if not ok then
    if not pipe:is_closing() then
      pipe:close()
    end
    vim.schedule(function()
      cb(tostring(err))
    end)
  end
end

-- ---------------------------------------------------------------------------------------------------------------
-- WSL: TCP listener and discovery file
-- ---------------------------------------------------------------------------------------------------------------

M.server = nil ---@type uv.uv_tcp_t|nil
M.port = nil
M.token = nil
M.discovery_file = nil
M.discovery_dir = nil
M.on_client = nil
M.listen_waiters = {} ---@type fun(err: string|nil)[]

--- A random hex token of `bytes` bytes.
function M.random_hex(bytes)
  local raw = vim.uv.random(bytes)
  if type(raw) ~= "string" or #raw ~= bytes then
    error("could not get random bytes")
  end
  return (raw:gsub(".", function(c)
    return string.format("%02x", c:byte())
  end))
end

local function trim(s)
  return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

--- Finds the discovery folder; `cb(dir_or_nil, err)` runs on the main loop.
function M.resolve_discovery_dir(cb)
  if config.options.wsl_discovery_dir then
    cb(config.options.wsl_discovery_dir)
    return
  end
  M.resolve_local_app_data(function(lad, err)
    if not lad then
      cb(nil, err)
      return
    end
    M.discovery_dir = lad .. "/Contrepoint/wsl"
    cb(M.discovery_dir)
  end)
end

--- The Windows user's %LOCALAPPDATA% as a WSL path (asked once through cmd.exe and wslpath); `cb(path_or_nil, err)`.
function M.resolve_local_app_data(cb)
  if M.local_app_data then
    cb(M.local_app_data)
    return
  end
  if vim.fn.executable("cmd.exe") ~= 1 then
    cb(nil, "cmd.exe is not reachable (WSL interop off?)")
    return
  end
  local cwd = vim.fn.isdirectory("/mnt/c") == 1 and "/mnt/c" or nil
  local function fail(err)
    vim.schedule(function()
      cb(nil, err)
    end)
  end
  -- /d: no AutoRun command of the user's, whose output would land in front of the path.
  local ok, err = pcall(vim.system, { "cmd.exe", "/d", "/c", "echo %LOCALAPPDATA%" }, { text = true, cwd = cwd }, function(res)
    local win = trim(res.stdout)
    if res.code ~= 0 or win == "" or win:find("%%") then
      fail("could not read %LOCALAPPDATA% from Windows")
      return
    end
    local ok2, err2 = pcall(vim.system, { "wslpath", "-u", win }, { text = true }, function(res2)
      vim.schedule(function()
        local unix = trim(res2.stdout)
        if res2.code ~= 0 or unix == "" then
          cb(nil, "wslpath could not map " .. win)
          return
        end
        M.local_app_data = unix
        cb(unix)
      end)
    end)
    if not ok2 then
      fail("could not run wslpath: " .. tostring(err2))
    end
  end)
  if not ok then
    fail("could not run cmd.exe: " .. tostring(err))
  end
end

--- Writes the discovery file atomically (to a new private temp file, then renamed). Returns the file path or nil, err.
function M.write_discovery(dir, info)
  if vim.fn.isdirectory(dir) == 0 then
    -- mkdir() throws (E739) on some failures rather than returning 0.
    local made, merr = pcall(vim.fn.mkdir, dir, "p")
    if not made or merr == 0 then
      return nil, "could not create " .. dir .. (made and "" or ": " .. tostring(merr))
    end
  end
  local distro = (vim.env.WSL_DISTRO_NAME or "linux"):gsub("[^%w%-_.]", "_")
  local file = string.format("%s/nvim-%s-%d.json", dir, distro, vim.uv.os_getpid())
  -- The file holds the pipe's token: the temp file has a name nobody can guess and is made new (never one already
  -- there, nor through a link) and readable by this user alone.
  local okr, rnd = pcall(M.random_hex, 8)
  if not okr then
    return nil, rnd
  end
  local tmp = file .. "." .. rnd .. ".tmp"
  -- Encoded before the file is made: an encoding error leaves no open file nor temp file behind.
  local oke, data = pcall(vim.json.encode, info)
  if not oke then
    return nil, data
  end
  local fd, err = vim.uv.fs_open(tmp, "wx", tonumber("600", 8))
  if not fd then
    return nil, err
  end
  local wrote, werr = vim.uv.fs_write(fd, data)
  local closed, cerr = vim.uv.fs_close(fd)
  if wrote ~= #data or not closed then
    os.remove(tmp)
    return nil, werr or cerr or "could not write " .. tmp
  end
  -- vim.uv.fs_rename replaces an existing file on Windows too (os.rename does not).
  local ok, rerr = vim.uv.fs_rename(tmp, file)
  if not ok then
    os.remove(tmp)
    return nil, rerr
  end
  return file
end

function M.remove_discovery()
  if M.discovery_file then
    os.remove(M.discovery_file)
    M.discovery_file = nil
  end
end

--- Starts listening on 127.0.0.1 and writes the discovery file. `on_client(stream)` gets each accepted connection
--- on the main loop; `cb(err)` runs once the discovery file is written (or failed).
function M.listen_tcp(on_client, cb)
  cb = cb or function() end
  if M.server then
    M.on_client = on_client
    if M.discovery_file then
      cb(nil)
    else
      -- Still asking Windows for the discovery folder: ready only once the file is written, as for the first call.
      table.insert(M.listen_waiters, cb)
    end
    return
  end
  local server = vim.uv.new_tcp()
  if not server then
    cb("could not create a TCP handle")
    return
  end
  local ok, err = pcall(function()
    assert(server:bind("127.0.0.1", 0))
    assert(server:listen(16, function(lerr)
      if lerr then
        return
      end
      local client = vim.uv.new_tcp()
      if not client then
        return
      end
      if not server:accept(client) then
        client:close()
        return
      end
      vim.schedule(function()
        if M.on_client then
          M.on_client(client)
        else
          client:close()
        end
      end)
    end))
  end)
  if not ok then
    if not server:is_closing() then
      server:close()
    end
    cb("could not listen on 127.0.0.1: " .. tostring(err))
    return
  end
  M.server = server
  M.on_client = on_client
  M.port = server:getsockname().port
  M.token = M.random_hex(32)
  log.info("Listening on 127.0.0.1:%d", M.port)
  -- This listener's callers: the first, and any listen_tcp made before its discovery file is written.
  local waiters = { cb }
  M.listen_waiters = waiters
  local function finish(e)
    if M.listen_waiters == waiters then
      M.listen_waiters = {}
    end
    for _, w in ipairs(waiters) do
      w(e)
    end
  end

  M.resolve_discovery_dir(function(dir, derr)
    -- Stopped, or stopped and started again while %LOCALAPPDATA% was asked for: this listener is gone, and the newer
    -- one writes its own file (stopping it here on a failure would end the wrong listener).
    if M.server ~= server then
      return finish("stopped")
    end
    -- A failure stops listening: an open listener without a discovery file looks ready to the next listen_tcp, yet the
    -- app can never find it.
    if not dir then
      log.error("WSL discovery folder not found: %s", derr)
      M.stop_listening()
      return finish(derr)
    end
    local file, werr = M.write_discovery(dir, {
      port = M.port,
      token = M.token,
      distro = vim.env.WSL_DISTRO_NAME or "",
      pid = vim.uv.os_getpid(),
      protocolVersion = M.PROTOCOL_VERSION,
    })
    if not file then
      log.error("Could not write the discovery file in %s: %s", dir, tostring(werr))
      M.stop_listening()
      return finish(werr)
    end
    M.discovery_file = file
    log.info("Discovery file %s", file)
    finish(nil)
  end)
end

function M.stop_listening()
  M.remove_discovery()
  if M.server and not M.server:is_closing() then
    M.server:close()
  end
  M.server = nil
  M.port = nil
  M.token = nil
  M.on_client = nil
end

function M.is_listening()
  return M.server ~= nil
end

return M
