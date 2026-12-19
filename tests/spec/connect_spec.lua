local config = require("contrepoint.config")
local state = require("contrepoint.state")
local transport = require("contrepoint.transport")
local launcher = require("contrepoint.launcher")

--- A stream that reads nothing (unless the test feeds `s.reader`) and closes quietly.
local function fake_stream()
  local s = { closed = false, written = {} }
  function s:read_start(cb)
    self.reader = cb
  end
  function s:read_stop() end
  function s:write(data, cb)
    self.written[#self.written + 1] = data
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
--- stream (the last in `counts.stream`), with `opts.pipe_token` as the Windows pipe's token. `counts.connects` counts the
--- connects; everything is put back after.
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
      counts.stream = fake_stream()
      cb(nil, counts.stream, opts.pipe_token)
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

T.test("a Windows pipe with a token is connected only once the app's hello carries it, and retried after a wrong one", function()
  local token = string.rep("a", 64)
  local function hello(t)
    return vim.json.encode({ jsonrpc = "2.0", id = 1, method = "editor/hello",
      params = { appVersion = "1.0.3", protocolVersion = 1, appPid = 1, pipeToken = t } }) .. "\n"
  end
  with_fake_pipe({ pipe_token = token, config = { auto_connect = true, reconnect_interval_ms = 20 } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "startup", quiet = true })
    T.wait(function()
      return counts.stream ~= nil and counts.stream.reader ~= nil
    end, 2000, "connected to the pipe")
    -- No hello yet: not the session's, and no other attempt meanwhile (the reconnect timer runs every 20 ms).
    vim.wait(200)
    T.ok(not state.connected(), "not adopted before the hello")
    T.eq(1, counts.connects)

    -- A hello with another token: closed, and the pipe tried again.
    local first = counts.stream
    first.reader(nil, hello(string.rep("b", 64)))
    T.wait(function()
      return first.closed and counts.connects >= 2 and counts.stream ~= first and counts.stream.reader ~= nil
    end, 2000, "closed and retried")
    T.ok(not state.connected())

    -- The app's own hello: the session's.
    counts.stream.reader(nil, hello(token))
    T.wait(function()
      return state.connected()
    end, 2000, "adopted after the hello")
  end)
end)

T.test("disconnect or shutdown closes a Windows pipe connection still waiting for the app's hello; it is never adopted", function()
  local token = string.rep("a", 64)
  local function hello(t)
    return vim.json.encode({ jsonrpc = "2.0", id = 1, method = "editor/hello",
      params = { appVersion = "1.0.3", protocolVersion = 1, appPid = 1, pipeToken = t } }) .. "\n"
  end
  for _, stop in ipairs({ "disconnect", "shutdown" }) do
    with_fake_pipe({ pipe_token = token, config = { auto_connect = false } }, function(counts)
      local cp = require("contrepoint")
      cp.connect({ reason = "startup", quiet = true })
      T.wait(function()
        return counts.stream ~= nil and counts.stream.reader ~= nil
      end, 2000, "connected to the pipe")
      local waiting = counts.stream
      cp[stop]()
      T.ok(waiting.closed, stop .. " closes the connection waiting for the hello")

      -- Connected again at once: a new attempt (the old one ended), and the old connection's late hello adopts nothing.
      cp.connect({ reason = "startup", quiet = true })
      T.wait(function()
        return counts.connects == 2 and counts.stream ~= waiting and counts.stream.reader ~= nil
      end, 2000, "a new attempt after " .. stop)
      waiting.reader(nil, hello(token))
      vim.wait(50)
      T.ok(not state.connected(), "the old connection is not adopted")

      counts.stream.reader(nil, hello(token))
      T.wait(function()
        return state.connected()
      end, 2000, "the new connection is adopted after its hello")
    end)
  end
end)

--- The `editor/leaving` reasons the stream carried, in order.
local function leavings(stream)
  local reasons = {}
  for _, data in ipairs(stream.written) do
    for line in data:gmatch("[^\n]+") do
      local ok, msg = pcall(vim.json.decode, line)
      if ok and type(msg) == "table" and msg.method == "editor/leaving" then
        reasons[#reasons + 1] = msg.params.reason
      end
    end
  end
  return reasons
end

local HELLO = vim.json.encode({ jsonrpc = "2.0", id = 1, method = "editor/hello",
  params = { appVersion = "1.0.3", protocolVersion = 1, appPid = 1 } }) .. "\n"

T.test("disconnect, a project change and shutdown tell the app the editor leaves; a dropped connection says nothing", function()
  local cases = {
    { "disconnect", function(cp) cp.disconnect() end },
    { "folderClosed", function(cp) cp.disconnect("folderClosed") end },
    { "windowClosing", function(cp) cp.shutdown() end },
  }
  for _, case in ipairs(cases) do
    with_fake_pipe({ config = { auto_connect = false } }, function(counts)
      local cp = require("contrepoint")
      cp.connect({ reason = "startup", quiet = true })
      T.wait(function()
        return state.connected() and counts.stream.reader ~= nil
      end, 2000, "connected")
      counts.stream.reader(nil, HELLO)
      T.wait(function()
        return state.hello_done
      end, 2000, "hello answered")
      local stream = counts.stream
      case[2](cp)
      T.ok(not state.connected(), case[1] .. ": the session is no longer the app's")
      T.wait(function()
        return stream.closed
      end, 2000, case[1] .. ": closed once the notice is written")
      T.eq({ case[1] }, leavings(stream), case[1])
    end)
  end

  -- A connection that ends otherwise (the app went, an error) sends nothing: the app takes it as lost.
  with_fake_pipe({ config = { auto_connect = false } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "startup", quiet = true })
    T.wait(function()
      return state.connected() and counts.stream.reader ~= nil
    end, 2000, "connected")
    counts.stream.reader(nil, HELLO)
    T.wait(function()
      return state.hello_done
    end, 2000, "hello answered")
    local stream = counts.stream
    state.conn:close("the app went away")
    T.ok(stream.closed)
    T.eq({}, leavings(stream))
  end)

  -- Before the hello the app has no session to leave: disconnect just closes.
  with_fake_pipe({ config = { auto_connect = false } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "startup", quiet = true })
    T.wait(function()
      return state.connected() and counts.stream.reader ~= nil
    end, 2000, "connected")
    local stream = counts.stream
    cp.disconnect()
    T.ok(stream.closed)
    T.eq({}, leavings(stream))
  end)
end)

T.test("a disconnect or a lost connection forgets the app, the queued on-ready callbacks and a command's reason", function()
  for _, ending in ipairs({ "disconnect", "lost" }) do
    with_fake_pipe({ config = { auto_connect = false } }, function(counts)
      local cp = require("contrepoint")
      cp.connect({ reason = "startup", quiet = true })
      T.wait(function()
        return state.connected() and counts.stream.reader ~= nil
      end, 2000, "connected")
      counts.stream.reader(nil, HELLO)
      T.wait(function()
        return state.hello_done
      end, 2000, "hello answered")
      T.ok(state.app ~= nil, "the app is known")
      local ran = false
      state.after_hello = { function() ran = true end }
      state.reason = "command"
      if ending == "disconnect" then
        cp.disconnect()
      else
        state.conn:close("the app went away")
      end
      T.eq(nil, state.app, ending)
      T.eq({}, state.after_hello, ending)
      T.eq("startup", state.reason, ending)
      T.ok(not ran, ending)
    end)
  end
end)

T.test("a connect made while the last connection is still leaving keeps its on-ready callback and reason", function()
  with_fake_pipe({ config = { auto_connect = false, start_app = false } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "startup", quiet = true })
    T.wait(function()
      return state.connected() and counts.stream.reader ~= nil
    end, 2000, "connected")
    counts.stream.reader(nil, HELLO)
    T.wait(function()
      return state.hello_done
    end, 2000, "hello answered")
    local stream = counts.stream
    cp.disconnect()
    T.ok(not stream.closed and state.conn ~= nil and state.conn.leaving, "still leaving")
    -- The app is gone meanwhile: the connect fails at once and waits for the next session.
    counts.pipe_up = false
    local ready = function() end
    cp.connect({ reason = "command", quiet = true, on_ready = ready })
    T.wait(function()
      return stream.closed and state.conn == nil
    end, 2000, "the leaving connection closed")
    T.eq({ ready }, state.after_hello)
    T.eq("command", state.reason)
  end)
end)

T.test("a project change's reconnect does not run after a shutdown or a disconnect that came first", function()
  local workspace = require("contrepoint.workspace")
  for _, stop in ipairs({ "shutdown", "disconnect", "none" }) do
    local real = { resolve = workspace.resolve, same = workspace.same }
    with_fake_pipe({ config = { auto_connect = false } }, function(counts)
      local cp = require("contrepoint")
      cp.connect({ reason = "startup", quiet = true })
      T.wait(function()
        return state.connected() and counts.stream.reader ~= nil
      end, 2000, "connected")
      counts.stream.reader(nil, HELLO)
      T.wait(function()
        return state.hello_done and state.project ~= nil
      end, 2000, "hello answered")
      local elsewhere = vim.tbl_extend("force", state.project, { root = state.project.root .. "/other" })
      workspace.resolve = function()
        return elsewhere
      end
      workspace.same = function()
        return false
      end
      local ok, err = pcall(function()
        cp._on_dir_changed("global")
        if stop ~= "none" then
          cp[stop]()
        end
        vim.wait(200)
        T.eq(stop == "none" and 2 or 1, counts.connects, stop)
      end)
      workspace.resolve, workspace.same = real.resolve, real.same
      T.ok(ok, err)
    end)
  end
end)

T.test("a hello whose connection closed or was replaced before its answer settled starts nothing", function()
  local host = require("contrepoint.host")
  local saved = { conn = state.conn, hello = state.hello_done, after = state.after_hello, project = state.project }
  local ok, err = pcall(function()
    local live, gone = { closed = false }, { closed = true }
    for _, conn in ipairs({ gone, { closed = false } }) do
      state.conn, state.hello_done = live, false
      local ran = false
      state.after_hello = { function() ran = true end }
      host.handlers["editor/hello"]({ appVersion = "1.0.3", protocolVersion = 1, appPid = 1 }, function() end, conn)
      vim.wait(50)
      T.ok(not state.hello_done, "no session started")
      T.ok(not ran, "the queue waits for the next hello")
    end
    -- The connection's own hello does start it.
    host.handlers["editor/hello"]({ appVersion = "1.0.3", protocolVersion = 1, appPid = 1 }, function() end, live)
    T.wait(function()
      return state.hello_done
    end, 1000, "the session started")
  end)
  require("contrepoint.focus").clear_title()
  state.conn, state.hello_done, state.after_hello, state.project = saved.conn, saved.hello, saved.after, saved.project
  T.ok(ok, err)
end)

T.test("a connect while the pipe is being dialled waits for that dial instead of failing at once", function()
  with_fake_pipe({ config = { start_app = true } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "startup", quiet = true })
    cp.connect({ reason = "command" })
    T.wait(function()
      return state.connected()
    end, 2000, "connected")
    vim.wait(50)
    T.eq(1, counts.connects, "one dial")
    T.eq(0, counts.started, "no app started for the second connect")
  end)
end)

T.test("a dial started before a disconnect is not adopted; a connect made since dials again", function()
  with_fake_pipe({ config = { auto_connect = false } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "startup", quiet = true })
    T.eq(1, counts.connects, "dialling")
    cp.disconnect()
    cp.connect({ reason = "startup", quiet = true })
    T.wait(function()
      return state.connected()
    end, 2000, "connected")
    T.eq(2, counts.connects, "dialled again")
    T.ok(state.conn.stream == counts.stream, "the newer dial's connection is the session's")
  end)
end)

T.test("connect, disconnect, connect, disconnect, connect while dialling: one dial for the latest, no app started", function()
  with_fake_pipe({ config = { start_app = true } }, function(counts)
    local cp = require("contrepoint")
    cp.connect({ reason = "command" })
    T.eq(1, counts.connects, "dialling")
    cp.disconnect()
    cp.connect({ reason = "command" })
    cp.disconnect()
    cp.connect({ reason = "command" })
    T.wait(function()
      return state.connected()
    end, 2000, "connected")
    vim.wait(100)
    T.eq(2, counts.connects, "the first dial and one for the latest connect")
    T.ok(state.conn.stream == counts.stream, "the latest dial's connection is the session's")
    T.eq(0, counts.started, "no app started")
  end)
end)

T.test("editor/detached drops the highlight and the watched files; the connection stays", function()
  with_fake_pipe({ config = { auto_connect = false } }, function(counts)
    local cp = require("contrepoint")
    local highlight = require("contrepoint.highlight")
    local events = require("contrepoint.events")
    cp.connect({ reason = "startup", quiet = true })
    T.wait(function()
      return state.connected() and counts.stream.reader ~= nil
    end, 2000, "connected")
    counts.stream.reader(nil, HELLO)
    T.wait(function()
      return state.hello_done
    end, 2000, "hello answered")
    local buf, path = T.file("detached.txt", "one\ntwo\n")
    highlight.set(buf, { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 3 } }, "change")
    events.set_watched({ path })
    T.ok(highlight.get() ~= nil and next(events.watched) ~= nil, "set up")
    counts.stream.reader(nil, vim.json.encode({ jsonrpc = "2.0", method = "editor/detached", params = {} }) .. "\n")
    T.wait(function()
      return highlight.get() == nil
    end, 2000, "highlight cleared")
    T.eq({}, events.watched)
    T.ok(state.connected(), "still connected")
  end)
end)
