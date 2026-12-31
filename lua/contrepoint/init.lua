-- contrepoint.nvim: the Neovim side of Contrepoint's editor protocol.
local config = require("contrepoint.config")
local log = require("contrepoint.log")
local state = require("contrepoint.state")

local M = {}

M.version = "0.1.6"

local reconnect_timer = nil
local connecting = false
local augroup = nil
-- Set once Neovim is exiting: nothing may schedule a reconnect after that (until an explicit connect).
local shutting_down = false
-- Windows: the native-pipe connection waiting for the app's hello with the pipe's token (not yet state.conn). A
-- disconnect or shutdown closes it, so it never becomes the session's.
local pending_conn = nil
-- Raised by each disconnect and shutdown: a connection made before one is never adopted after it, even by a later
-- connect.
local generation = 0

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

--- Forgets what the ended session's hello would have used: the app's identity, the queued on-ready callbacks and a
--- command's reason, so none of it carries over to an unrelated later connection.
local function reset_session()
  state.app = nil
  state.after_hello = {}
  state.reason = "startup"
end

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
  state.app = nil
  -- A connect already under way (a reconnect, or one made while this connection was leaving) owns the queue and the
  -- reason by now; otherwise they belonged to this session. A leaving connection's session was over before it closed:
  -- it had its hello (which empties the queue and resets the reason), so what is there now was queued by a connect made
  -- during the leave, even one that failed at once (no pipe yet) or waits for the app (WSL).
  if not conn.leaving and not connecting and pending_conn == nil then
    reset_session()
  end
  require("contrepoint.events").disable()
  require("contrepoint.highlight").clear()
  require("contrepoint.focus").clear_title()
  log.info("Disconnected from the app (%s)", tostring(reason))
  if not config.is_wsl() and not stopped() and config.options.auto_connect then
    M._schedule_reconnect()
  end
end

--- `token`: the WSL connection's (editor/auth). `pipe_token`: the Windows pipe's (the hello's pipeToken). A connection
--- with either is adopted (made the session's, logged "Connected") only once the token matched; until then it gets 10 s.
--- `settled(ok)`, when given, runs once: true when the connection was adopted, false when it closed before.
on_stream = function(stream, token, pipe_token, settled)
  local made_in = generation
  local function settle(ok)
    local s = settled
    settled = nil
    if s then
      s(ok)
    end
  end
  local rpc = require("contrepoint.rpc")
  local conn = rpc.new(stream, {
    handlers = require("contrepoint.host").handlers,
    notifications = require("contrepoint.host").notifications,
    auth_token = token,
    pipe_token = pipe_token,
    on_close = function(c, reason)
      settle(false)
      on_closed(c, reason)
    end,
    on_auth = function(c)
      if stopped() or made_in ~= generation then
        -- Disconnected (or exiting) while the app proved itself, even when connected again since.
        c:close("disconnected by the user")
        return
      end
      adopt(c)
      settle(true)
    end,
  })
  if token == nil and pipe_token == nil then
    adopt(conn)
    settle(true)
  else
    -- An unauthenticated connection gets a few seconds to send its token (WSL), or its hello with the pipe's token.
    local why = token ~= nil and "no editor/auth in time" or "no editor/hello with the pipe's token in time"
    vim.defer_fn(function()
      if not conn.authenticated and not conn.closed then
        conn:close(why)
      end
    end, 10000)
  end
  conn:start()
  return conn
end

-- The callbacks waiting for the dial under way, each with the generation it was made in.
local dial_waiters = {}

--- One attempt at the native pipe; `cb(true)` when connected. A call while a dial is under way waits for that dial,
--- unless a disconnect came between: a dial from before one is not this call's, and it dials again.
try_pipe = function(cb)
  local transport = require("contrepoint.transport")
  if connecting then
    table.insert(dial_waiters, { cb = cb, gen = generation })
    return
  end
  if not transport.pipe_exists() then
    transport.token_not_refused()
    cb(false)
    return
  end
  connecting = true
  local dialed_in = generation
  dial_waiters = { { cb = cb, gen = dialed_in } }
  local function done(ok)
    connecting = false
    local waiters = dial_waiters
    dial_waiters = {}
    for _, w in ipairs(waiters) do
      -- Only a waiter of the current generation dials again: one from a generation since disconnected is answered.
      if w.gen == generation and w.gen ~= dialed_in and not stopped() then
        try_pipe(w.cb)
      else
        w.cb(ok and w.gen == dialed_in)
      end
    end
  end
  transport.connect_pipe(config.options.pipe_name, function(err, pipe, pipe_token)
    if err or not pipe then
      done(false)
      return
    end
    if stopped() or dialed_in ~= generation then
      -- disconnected (or exiting) while the pipe was connecting, even when connected again since
      pipe:close()
      done(false)
      return
    end
    if state.connected() then
      pipe:close()
      done(true)
      return
    end
    if pipe_token == nil then
      on_stream(pipe, nil, nil)
      done(true)
      return
    end
    -- Windows: not connected (nor another attempt made, nor retrying stopped) before the app's hello carries the
    -- pipe's token; a connection closed before it is a failed attempt, retried as usual. Kept as pending_conn
    -- meanwhile, for disconnect and shutdown to close.
    local settled = false
    local conn
    conn = on_stream(pipe, nil, pipe_token, function(ok)
      settled = true
      if pending_conn == conn then
        pending_conn = nil
      end
      done(ok)
    end)
    if not settled then
      pending_conn = conn
    end
  end)
end

--- Closes the native-pipe connection still waiting for the app's hello (its close ends the attempt), and raises the
--- generation so that nothing made before is adopted.
local function drop_pending(reason)
  generation = generation + 1
  local conn = pending_conn
  pending_conn = nil
  if conn and not conn.closed then
    conn:close(reason)
  end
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
      -- The apps raise their own window; the terminal cannot.
      require("contrepoint.launcher").show_terminal()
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

  local made_in = generation
  try_pipe(function(ok)
    -- Disconnected (or exiting) while the pipe was tried, even when connected again since: no app is started for it.
    if ok or stopped() or made_in ~= generation then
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

--- How long a leave waits for `editor/leaving` to be written before the connection closes anyway.
M.LEAVE_TIMEOUT_MS = 1000

--- Ends the session's connection on purpose: `editor/leaving` `{ reason }` first ("folderClosed", "windowClosing" or
--- "disconnect"), so the app knows the editor left and was not lost, then the connection closes once it is written.
--- Best effort: before the hello (the app has no session yet) it just closes, which the app takes as a loss.
--- Returns the connection, closed or closing.
local function leave(reason, why)
  local conn = state.conn
  if not conn or conn.closed then
    return nil
  end
  if state.hello_done then
    conn:notify_and_close("editor/leaving", { reason = reason }, why, M.LEAVE_TIMEOUT_MS)
  else
    conn:close(why)
  end
  return conn
end

--- Ends the session; nothing reconnects until the next connect. `reason` (internal): why the plugin leaves, the
--- user's disconnect when not given.
---@param reason? "disconnect"|"folderClosed"
function M.disconnect(reason)
  state.user_disconnected = true
  stop_reconnect()
  drop_pending("disconnected by the user")
  reset_session()
  if reason == "folderClosed" then
    leave("folderClosed", "the project changed")
  else
    leave("disconnect", "disconnected by the user")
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
  M.disconnect("folderClosed")
  -- Neovim exiting or a disconnect before the reconnect runs: it does not run.
  local gen = generation
  vim.schedule(function()
    if shutting_down or generation ~= gen then
      return
    end
    M.connect({ reason = "startup", start = false, quiet = true })
  end)
end

--- Asks the app to come forward (connecting first when needed).
function M.focus_app()
  local function focus()
    state.notify("window/focusBrain")
    -- The apps raise their own window; the terminal cannot.
    require("contrepoint.launcher").show_terminal()
  end
  if state.connected() and state.hello_done then
    focus()
    return
  end
  M.connect({ reason = "command", on_ready = focus })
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
--- The app hears the editor leave (`editor/leaving` "windowClosing"): Neovim waits for it, at most LEAVE_TIMEOUT_MS.
function M.shutdown()
  shutting_down = true
  stop_reconnect()
  drop_pending("Neovim is exiting")
  local conn = leave("windowClosing", "Neovim is exiting")
  if conn and not conn.closed then
    vim.wait(M.LEAVE_TIMEOUT_MS + 100, function()
      return conn.closed
    end, 10)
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
