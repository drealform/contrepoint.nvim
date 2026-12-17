-- How the plugin reaches the app.
--   Native: the app serves a named pipe (a Unix socket on Linux and macOS); the plugin connects.
--   WSL: the plugin listens on 127.0.0.1 and writes a discovery file under the Windows user's %LOCALAPPDATA%; the
--        Windows app connects and authenticates with the token from that file.
local config = require("contrepoint.config")
local log = require("contrepoint.log")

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
--- used. On Windows the app's pipe admits only its own user.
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

--- Connects to the app's pipe; `cb(err, pipe)` runs on the main loop.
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
        cb(cerr)
      else
        cb(nil, pipe)
      end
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

--- Writes the discovery file atomically (to .tmp, then renamed). Returns the file path or nil, err.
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
  local tmp = file .. ".tmp"
  local f, err = io.open(tmp, "wb")
  if not f then
    return nil, err
  end
  local wrote, werr = f:write(vim.json.encode(info))
  local closed, cerr = f:close()
  if not wrote or not closed then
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
    cb(nil)
    return
  end
  local server = vim.uv.new_tcp()
  local ok, err = pcall(function()
    assert(server:bind("127.0.0.1", 0))
    assert(server:listen(16, function(lerr)
      if lerr then
        return
      end
      local client = vim.uv.new_tcp()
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

  M.resolve_discovery_dir(function(dir, derr)
    -- Stopped, or stopped and started again while %LOCALAPPDATA% was asked for: this listener is gone, and the newer
    -- one writes its own file (stopping it here on a failure would end the wrong listener).
    if M.server ~= server then
      return cb("stopped")
    end
    -- A failure stops listening: an open listener without a discovery file looks ready to the next listen_tcp, yet the
    -- app can never find it.
    if not dir then
      log.error("WSL discovery folder not found: %s", derr)
      M.stop_listening()
      return cb(derr)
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
      return cb(werr)
    end
    M.discovery_file = file
    log.info("Discovery file %s", file)
    cb(nil)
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
