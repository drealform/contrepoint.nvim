local config = require("contrepoint.config")
local state = require("contrepoint.state")
local transport = require("contrepoint.transport")
local launcher = require("contrepoint.launcher")

--- A stream that reads nothing and closes quietly.
local function fake_stream()
  local s = { closed = false }
  function s:read_start() end
  function s:read_stop() end
  function s:write(_, cb)
    if cb then
      cb()
    end
  end
  function s:is_closing()
    return self.closed
  end
  function s:close()
    self.closed = true
  end
  return s
end

--- Runs `fn(counts)` with the pipe stubbed: it exists when `counts.pipe_up`, and each connect succeeds with a fake
--- stream. `counts.connects` counts the connects; everything is put back after.
local function with_fake_pipe(opts, fn)
  local real = {
    pipe_exists = transport.pipe_exists, connect_pipe = transport.connect_pipe,
    find = launcher.find, start = launcher.start, notify = vim.notify,
  }
  local counts = { connects = 0, pipe_up = opts.pipe_up ~= false, started = 0 }
  transport.pipe_exists = function()
    return counts.pipe_up
  end
  transport.connect_pipe = function(_, cb)
    counts.connects = counts.connects + 1
    vim.schedule(function()
      cb(nil, fake_stream())
    end)
  end
  launcher.find = function(cb)
    cb("fake-app")
  end
  launcher.start = function()
    counts.started = counts.started + 1
    return true
  end
  vim.notify = function() end
  config.setup(vim.tbl_extend("force", { wsl = "off", log_level = vim.log.levels.OFF }, opts.config or {}))
  local ok, err = pcall(fn, counts)
  local cp = require("contrepoint")
  cp.disconnect()
  transport.pipe_exists, transport.connect_pipe = real.pipe_exists, real.connect_pipe
  launcher.find, launcher.start, vim.notify = real.find, real.start, real.notify
  state.user_disconnected = false
  config.setup({})
  T.ok(ok, err)
end

T.test("shutdown closes the connection without scheduling a reconnect", function()
  with_fake_pipe({ config = { auto_connect = true, reconnect_interval_ms = 20 } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "startup", quiet = true })
    T.wait(function()
      return state.connected()
    end, 2000, "connected")
    T.eq(1, counts.connects)
    cp.shutdown()
    T.ok(not state.connected(), "closed")
    -- a reconnect timer would have tried the pipe several times by now
    vim.wait(200)
    T.eq(1, counts.connects, "no reconnect after shutdown")
    T.ok(not state.connected())
  end)
end)

T.test("a connection lost while auto-connecting is retried (the reconnect still works)", function()
  with_fake_pipe({ config = { auto_connect = true, reconnect_interval_ms = 20 } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "startup", quiet = true })
    T.wait(function()
      return state.connected()
    end, 2000, "connected")
    state.conn:close("the app went away")
    T.wait(function()
      return counts.connects >= 2 and state.connected()
    end, 2000, "reconnected")
  end)
end)

T.test("disconnect while the started app is awaited: the retries stop and nothing connects", function()
  with_fake_pipe({ pipe_up = false, config = { start_app = true, connect_timeout_ms = 5000 } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "command" })
    T.eq(1, counts.started, "the app was started")
    cp.disconnect()
    -- the app comes up now: a retry (every 500 ms) would connect
    counts.pipe_up = true
    vim.wait(1200)
    T.eq(0, counts.connects, "no retry after disconnect")
    T.ok(not state.connected())
  end)
end)

T.test("the started app is connected to once it comes up", function()
  with_fake_pipe({ pipe_up = false, config = { start_app = true, connect_timeout_ms = 5000 } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "command" })
    counts.pipe_up = true
    T.wait(function()
      return state.connected()
    end, 2000, "connected by a retry")
    T.eq(1, counts.connects)
  end)
end)
