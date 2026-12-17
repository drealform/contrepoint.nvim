-- contrepoint.nvim: the Neovim side of Contrepoint's editor protocol.
local config = require("contrepoint.config")
local log = require("contrepoint.log")
local state = require("contrepoint.state")

local M = {}

M.version = "0.1.2"

local reconnect_timer = nil
local connecting = false
local augroup = nil
-- Set once Neovim is exiting: nothing may schedule a reconnect after that (until an explicit connect).
local shutting_down = false

--- True when no connection should be made now: the user disconnected, or Neovim is exiting.
local function stopped()
  return shutting_down or state.user_disconnected
end

-- One line that never waits for Enter (a long vim.notify message would, and hold the event loop meanwhile).
local function notify(msg, level)
  require("contrepoint.notice").show("Contrepoint: " .. msg, level or vim.log.levels.INFO)
end

local function stop_reconnect()
  if reconnect_timer then
    if not reconnect_timer:is_closing() then
      reconnect_timer:stop()
      reconnect_timer:close()
    end
    reconnect_timer = nil
  end
end

local adopt, on_closed, on_stream, try_pipe

--- Makes `conn` the session's connection (a newer connection replaces an older one).
adopt = function(conn)
  local old = state.conn
  state.conn = conn
  state.hello_done = false
  if old and old ~= conn then
    old:close("replaced by a newer connection")
  end
  stop_reconnect()
  require("contrepoint.events").enable()
  log.info("Connected to the app")
end

on_closed = function(conn, reason)
  if state.conn ~= conn then
    return
  end
  state.conn = nil
  state.hello_done = false
  state.project = nil
  require("contrepoint.events").disable()
  require("contrepoint.highlight").clear()
  require("contrepoint.focus").clear_title()
  log.info("Disconnected from the app (%s)", tostring(reason))
  if not config.is_wsl() and not stopped() and config.options.auto_connect then
    M._schedule_reconnect()
  end
end

on_stream = function(stream, token)
  local rpc = require("contrepoint.rpc")
  local conn = rpc.new(stream, {
    handlers = require("contrepoint.host").handlers,
    auth_token = token,
    on_close = on_closed,
    on_auth = function(c)
      adopt(c)
    end,
  })
  if token == nil then
    adopt(conn)
  else
    -- An unauthenticated connection gets a few seconds to send its token.
    vim.defer_fn(function()
      if not conn.authenticated and not conn.closed then
        conn:close("no editor/auth in time")
      end
    end, 10000)
  end
  conn:start()
  return conn
end

--- One attempt at the native pipe; `cb(true)` when connected.
try_pipe = function(cb)
  local transport = require("contrepoint.transport")
  if connecting then
    cb(false)
    return
  end
  if not transport.pipe_exists() then
    cb(false)
    return
  end
  connecting = true
  transport.connect_pipe(config.options.pipe_name, function(err, pipe)
    connecting = false
    if err or not pipe then
      cb(false)
      return
    end
    if stopped() then
      -- disconnected (or exiting) while the pipe was connecting
      pipe:close()
      cb(false)
      return
    end
    if state.connected() then
      pipe:close()
      cb(true)
      return
    end
    on_stream(pipe, nil)
    cb(true)
  end)
end

function M._schedule_reconnect()
  local interval = config.options.reconnect_interval_ms or 0
  if interval <= 0 or reconnect_timer or stopped() then
    return
  end
  reconnect_timer = vim.uv.new_timer()
  reconnect_timer:start(interval, interval, function()
    vim.schedule(function()
      if state.connected() or stopped() then
        stop_reconnect()
        return
      end
      try_pipe(function() end)
    end)
  end)
end

--- Tries the pipe every half second until connected (`cb(true)`) or the deadline (`cb(false)`); stops without a call
--- back once the user disconnected or Neovim is exiting.
local function retry_until(deadline_ms, cb)
  local start = vim.uv.now()
  local function attempt()
    if stopped() then
      return
    end
    try_pipe(function(ok)
      if stopped() then
        return
      elseif ok then
        cb(true)
      elseif vim.uv.now() - start >= deadline_ms then
        cb(false)
      else
        vim.defer_fn(attempt, 500)
      end
    end)
  end
  attempt()
end

local function start_app_then(cb)
  local launcher = require("contrepoint.launcher")
  launcher.find(function(path)
    if not path then
      notify("the app is not running and was not found: run :Contrepoint install, start it yourself, or set app_path", vim.log.levels.WARN)
      cb(false)
      return
    end
    if not launcher.start(path) then
      notify("could not start " .. path, vim.log.levels.WARN)
      cb(false)
      return
    end
    notify("starting the app…")
    cb(true)
  end)
end

---@class contrepoint.ConnectOpts
---@field reason? "startup"|"command" Default "command".
---@field start? boolean Start the app when it is not running (default: the start_app option, for commands).
---@field quiet? boolean No messages when the app is not there.
---@field on_ready? fun() Runs once the session has started.

--- Connects to the app (native), or listens for it (WSL). When already connected, a command sends editor/attach.
---@param opts? contrepoint.ConnectOpts
function M.connect(opts)
  opts = opts or {}
  local reason = opts.reason or "command"
  state.user_disconnected = false
  shutting_down = false

  if state.connected() then
    if reason == "command" then
      if state.hello_done then
        state.notify("editor/attach", { reason = "command" })
      else
        state.reason = "command"
      end
    end
    if opts.on_ready then
      if state.hello_done then
        opts.on_ready()
      else
        table.insert(state.after_hello, opts.on_ready)
      end
    end
    return
  end

  -- No project (Neovim's folder is the home folder or a drive root, and the file is in no project): no connection, so
  -- the app is never handed the whole home folder.
  local project, why = require("contrepoint.workspace").resolve()
  if not project then
    log.info("Not connecting: %s", why)
    if not opts.quiet then
      notify(why, vim.log.levels.WARN)
    end
    return
  end

  if reason == "command" then
    state.reason = "command"
  end
  if opts.on_ready then
    table.insert(state.after_hello, opts.on_ready)
  end
  local may_start = reason == "command" and opts.start ~= false and config.options.start_app

  if config.is_wsl() then
    local transport = require("contrepoint.transport")
    transport.listen_tcp(function(stream)
      on_stream(stream, transport.token)
    end, function(err)
      if err then
        if not opts.quiet then
          notify("could not offer the WSL connection: " .. tostring(err), vim.log.levels.ERROR)
        end
        return
      end
      if may_start then
        vim.defer_fn(function()
          if not state.connected() and transport.is_listening() and not stopped() then
            start_app_then(function() end)
          end
        end, 3000)
      end
    end)
    return
  end

  try_pipe(function(ok)
    -- Disconnected (or exiting) while the pipe was tried: no app is started for it.
    if ok or stopped() then
      return
    end
    if may_start then
      start_app_then(function(started)
        if started then
          retry_until(config.options.connect_timeout_ms or 20000, function(connected)
            if not connected then
              notify("the app did not answer in time", vim.log.levels.WARN)
            end
          end)
        end
      end)
    elseif reason == "command" then
      if not opts.quiet then
        notify("the app is not running", vim.log.levels.WARN)
      end
    else
      M._schedule_reconnect()
    end
  end)
end

--- Ends the session; nothing reconnects until the next connect.
function M.disconnect()
  state.user_disconnected = true
  stop_reconnect()
  if state.conn then
    state.conn:close("disconnected by the user")
  end
  if config.is_wsl() then
    require("contrepoint.transport").stop_listening()
  end
end

--- Neovim's folder changed (:cd, :tcd, or a project plugin). The app learns its workspace in the hello, so a new
--- project means a new session: the plugin reconnects and the app asks before it switches. A folder with no project
--- (the home folder) leaves the session as it is. Window-local :lcd is not a project change; 'autochdir' neither.
function M._on_dir_changed(scope)
  if scope ~= "global" and scope ~= "tabpage" then
    return
  end
  if not state.connected() or not state.hello_done or not state.project then
    return
  end
  local workspace = require("contrepoint.workspace")
  local project = workspace.resolve()
  if not project then
    log.info("Neovim's folder is now %s, which is no project; the app keeps %s", workspace.current_dir(), state.project.root)
    return
  end
  if workspace.same(project, state.project) then
    return
  end
  log.info("Neovim is now in %s: project %s, reconnecting", workspace.current_dir(), project.root)
  notify("the project is now " .. project.root .. "; reconnecting")
  M.disconnect()
  vim.schedule(function()
    M.connect({ reason = "startup", start = false, quiet = true })
  end)
end

--- Asks the app to come forward (connecting first when needed).
function M.focus_app()
  if state.connected() and state.hello_done then
    state.notify("window/focusBrain")
    return
  end
  M.connect({ reason = "command", on_ready = function()
    state.notify("window/focusBrain")
  end })
end

--- A one-line summary of the session.
function M.status()
  local transport = require("contrepoint.transport")
  local parts = {}
  if config.is_wsl() then
    if transport.is_listening() then
      parts[#parts + 1] = string.format("WSL, listening on 127.0.0.1:%d", transport.port)
      if transport.discovery_file then
        parts[#parts + 1] = "discovery " .. transport.discovery_file
      end
    else
      parts[#parts + 1] = "WSL, not listening"
    end
  else
    parts[#parts + 1] = "pipe " .. transport.pipe_path()
  end
  if state.connected() then
    local app = state.app or {}
    parts[#parts + 1] = state.hello_done
      and string.format("connected to the app %s (pid %s)", tostring(app.appVersion or "?"), tostring(app.appPid or "?"))
      or "connected, waiting for hello"
  else
    parts[#parts + 1] = "not connected"
  end
  return table.concat(parts, "; ")
end

--- Stops everything (VimLeavePre). Closing the connection must not schedule a reconnect: `shutting_down` is set first.
function M.shutdown()
  shutting_down = true
  stop_reconnect()
  if state.conn then
    state.conn:close("Neovim is exiting")
  end
  require("contrepoint.transport").stop_listening()
end

function M.setup(opts)
  config.setup(opts)
  local highlight = require("contrepoint.highlight")
  highlight.define_groups()
  augroup = vim.api.nvim_create_augroup("contrepoint", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", { group = augroup, callback = highlight.define_groups })
  vim.api.nvim_create_autocmd("VimLeavePre", { group = augroup, callback = M.shutdown })
  vim.api.nvim_create_autocmd("DirChanged", {
    group = augroup,
    callback = function(ev)
      M._on_dir_changed(ev.match)
    end,
  })
  require("contrepoint.disk").setup(augroup)
  if config.options.auto_connect then
    local function auto()
      M.connect({ reason = "startup", quiet = true })
    end
    if vim.v.vim_did_enter == 1 then
      auto()
    else
      vim.api.nvim_create_autocmd("VimEnter", { group = augroup, once = true, callback = auto })
    end
  end
end

return M
