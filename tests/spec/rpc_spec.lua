local rpc = require("contrepoint.rpc")

local function make(opts)
  local sent = {}
  opts = opts or {}
  opts.write = function(data)
    sent[#sent + 1] = data
  end
  local conn = rpc.new(nil, opts)
  return conn, sent
end

local function decoded(sent)
  return vim.tbl_map(function(s)
    T.eq("\n", s:sub(-1), "each message ends in a newline")
    return vim.json.decode(s)
  end, sent)
end

T.test("a request split over chunks is handled once complete", function()
  local seen = {}
  local conn, sent = make({ handlers = { ["x/echo"] = function(p)
    seen[#seen + 1] = p.v
    return { v = p.v }
  end } })
  conn:feed('{"jsonrpc":"2.0","id":1,"me')
  T.eq(0, #sent)
  conn:feed('thod":"x/echo","params":{"v":"é😀"}}')
  T.eq(0, #sent, "no newline yet")
  conn:feed("\n")
  T.eq({ "é😀" }, seen)
  T.eq({ { jsonrpc = "2.0", id = 1, result = { v = "é😀" } } }, decoded(sent))
end)

T.test("several messages in one chunk, CRLF and blank lines", function()
  local conn, sent = make({ handlers = { ["x/n"] = function(p)
    return p.n
  end } })
  conn:feed('{"jsonrpc":"2.0","id":1,"method":"x/n","params":{"n":1}}\r\n\n  \n{"jsonrpc":"2.0","id":"b","method":"x/n","params":{"n":2}}\n{"jsonrpc":"2.0","id":3,"method":"x/n","par')
  T.eq(2, #sent)
  conn:feed('ams":{"n":3}}\n')
  local d = decoded(sent)
  T.eq({ 1, "b", 3 }, { d[1].id, d[2].id, d[3].id })
  T.eq({ 1, 2, 3 }, { d[1].result, d[2].result, d[3].result })
end)

T.test("null results are sent as null, empty lists as []", function()
  local conn, sent = make({ handlers = {
    ["x/nil"] = function()
      return nil
    end,
    ["x/empty"] = function()
      return {}
    end,
  } })
  conn:feed('{"jsonrpc":"2.0","id":1,"method":"x/nil"}\n{"jsonrpc":"2.0","id":2,"method":"x/empty","params":null}\n')
  T.ok(sent[1]:find('"result":null', 1, true), sent[1])
  T.ok(sent[2]:find('"result":[]', 1, true), sent[2])
end)

T.test("errors: unknown method, bad params, failure", function()
  local conn, sent = make({ handlers = {
    ["x/bad"] = function()
      error(rpc.invalid_params("nope"))
    end,
    ["x/boom"] = function()
      error("kaput")
    end,
  } })
  conn:feed('{"jsonrpc":"2.0","id":1,"method":"x/none"}\n')
  conn:feed('{"jsonrpc":"2.0","id":2,"method":"x/bad"}\n')
  conn:feed('{"jsonrpc":"2.0","id":3,"method":"x/boom"}\n')
  conn:feed('{"jsonrpc":"2.0","id":4,"method":"x/bad","params":5}\n')
  local d = decoded(sent)
  T.eq(-32601, d[1].error.code)
  T.eq(-32602, d[2].error.code)
  T.eq("nope", d[2].error.message)
  T.eq(-32603, d[3].error.code)
  T.ok(d[3].error.message:find("kaput"), d[3].error.message)
  T.eq(-32602, d[4].error.code)
end)

T.test("an asynchronous handler answers later, once", function()
  local later
  local conn, sent = make({ handlers = { ["x/later"] = function(_, reply)
    later = reply
    return rpc.ASYNC
  end } })
  conn:feed('{"jsonrpc":"2.0","id":7,"method":"x/later"}\n')
  T.eq(0, #sent)
  later(true)
  later(false)
  T.eq({ { jsonrpc = "2.0", id = 7, result = true } }, decoded(sent))
end)

T.test("notifications reach their handler and get no answer; unknown ones are ignored", function()
  local got
  local conn, sent = make({ notifications = { ["x/note"] = function(p)
    got = p.a
  end } })
  conn:feed('{"jsonrpc":"2.0","method":"x/note","params":{"a":5}}\n{"jsonrpc":"2.0","method":"x/other"}\n')
  T.eq(5, got)
  T.eq(0, #sent)
  conn:notify("y/out", nil)
  conn:notify("y/with", { a = 1 })
  local d = decoded(sent)
  T.eq({ jsonrpc = "2.0", method = "y/out" }, d[1])
  T.eq({ jsonrpc = "2.0", method = "y/with", params = { a = 1 } }, d[2])
end)

T.test("with a token, the first line must be editor/auth with that token", function()
  local closed
  local conn, sent = make({ auth_token = "abc", handlers = { ["x/a"] = function()
    return 1
  end }, on_close = function(_, reason)
    closed = reason
  end })
  conn:feed('{"jsonrpc":"2.0","id":1,"method":"x/a"}\n')
  T.ok(closed, "closed on a request before auth")
  T.eq(0, #sent)

  closed = nil
  local conn2, sent2 = make({ auth_token = "abc", on_close = function(_, r)
    closed = r
  end })
  conn2:feed('{"jsonrpc":"2.0","method":"editor/auth","params":{"token":"abd"}}\n')
  T.ok(closed, "closed on a wrong token")
  T.eq(0, #sent2)

  closed = nil
  local authed = false
  local conn3, sent3 = make({ auth_token = "abc", on_auth = function()
    authed = true
  end, handlers = { ["x/a"] = function()
    return 1
  end }, on_close = function(_, r)
    closed = r
  end })
  conn3:feed('{"jsonrpc":"2.0","method":"editor/auth","params":{"token":"abc"}}\n{"jsonrpc":"2.0","id":1,"method":"x/a"}\n')
  T.ok(authed)
  T.eq(nil, closed)
  T.eq(1, decoded(sent3)[1].result)
end)

T.test("before editor/auth a long line closes the connection; after it, long lines are taken", function()
  local closed
  local conn = make({ auth_token = "abc", on_close = function(_, r)
    closed = r
  end })
  -- No newline ever comes: the bytes alone must not pile up.
  for _ = 1, 3 do
    conn:feed(string.rep("x", 2000))
  end
  T.ok(closed and closed:find("longer than", 1, true), tostring(closed))
  T.eq(0, conn.parts_len, "nothing kept after the close")

  closed = nil
  local seen
  local conn2, sent2 = make({ auth_token = "abc", handlers = { ["x/echo"] = function(p)
    seen = p.v
    return #p.v
  end }, on_close = function(_, r)
    closed = r
  end })
  conn2:feed('{"jsonrpc":"2.0","method":"editor/auth","params":{"token":"abc"}}\n{"jsonrpc":"2.0","id":1,"method":"x/echo","params":{"v":"')
  local big = string.rep("y", 100000)
  for _ = 1, 10 do
    conn2:feed(big) -- a 1 MB line in pieces
  end
  conn2:feed('"}}\n')
  T.eq(nil, closed)
  T.eq(1000000, #seen)
  T.eq(1000000, decoded(sent2)[1].result)
end)

T.test("after editor/auth a line past the limit closes the connection", function()
  local closed
  local old = rpc.MAX_LINE
  rpc.MAX_LINE = 100
  local conn = make({ on_close = function(_, r)
    closed = r
  end })
  conn:feed(string.rep("z", 60))
  T.eq(nil, closed)
  conn:feed(string.rep("z", 60))
  rpc.MAX_LINE = old
  T.ok(closed and closed:find("longer than 100", 1, true), tostring(closed))
end)

T.test("a request that cannot be sent is not left waiting for an answer", function()
  -- A stream whose write fails.
  local stream = { is_closing = function() return false end, close = function() end, read_stop = function() end }
  function stream.write()
    error("broken pipe")
  end
  local conn = rpc.new(stream, {})
  local called = false
  T.eq(false, conn:request("x/ask", {}, function()
    called = true
  end))
  T.eq({}, conn.pending)
  conn:close("done")
  T.ok(not called, "no answer for a request never sent")

  -- Not authenticated yet, or leaving: nothing is sent.
  local unauth, sent = make({ auth_token = "t" })
  T.eq(false, unauth:request("x/ask", {}, function() end))
  T.eq({}, sent)
  T.eq({}, unauth.pending)
end)
