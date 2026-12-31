local config = require("contrepoint.config")
local transport = require("contrepoint.transport")
local rpc = require("contrepoint.rpc")
local log = require("contrepoint.log")

local TOKEN = string.rep("a", 64)

--- A connection on no stream that expects `pipe_token`, answering editor/hello and x/echo; what it wrote, decoded.
local function make(pipe_token)
  local sent = {}
  local conn = rpc.new(nil, {
    pipe_token = pipe_token,
    write = function(data)
      sent[#sent + 1] = vim.json.decode(data)
    end,
    handlers = {
      ["editor/hello"] = function()
        return { hostKind = "neovim" }
      end,
      ["x/echo"] = function(p)
        return p
      end,
    },
  })
  return conn, sent
end

local function hello(id, token)
  return vim.json.encode({ jsonrpc = "2.0", id = id, method = "editor/hello",
    params = { appVersion = "1.0.3", protocolVersion = 1, appPid = 1, pipeToken = token } }) .. "\n"
end

--- Log lines recorded since `from`.
local function lines_since(from)
  return vim.list_slice(log.lines, from + 1)
end

T.test("the token file is under %LOCALAPPDATA%, or pipe_token_dir for an isolated app", function()
  local lad = vim.env.LOCALAPPDATA
  vim.env.LOCALAPPDATA = "C:\\Users\\u\\AppData\\Local"
  config.setup({})
  T.eq("C:\\Users\\u\\AppData\\Local\\Contrepoint\\pipe\\ContrepointEditor.token", transport.pipe_token_file())
  config.setup({ pipe_name = "X.editor", pipe_token_dir = "D:/profile/Contrepoint/pipe/" })
  T.eq("D:/profile/Contrepoint/pipe\\X.editor.token", transport.pipe_token_file())
  vim.env.LOCALAPPDATA = nil
  config.setup({})
  T.eq(nil, transport.pipe_token_file())
  vim.env.LOCALAPPDATA = lad
end)

T.test("the token file reads as missing when it is not there, unreadable on any other error, else its token without spaces", function()
  T.eq("unreadable", (transport.read_pipe_token(nil)))
  T.eq("missing", (transport.read_pipe_token(T.tmp .. "/no-such-dir/x.token")))
  T.eq("missing", (transport.read_pipe_token(T.tmp .. "/no-such.token")))
  -- A folder where the file should be: there, but not readable as a file.
  local kind, why = transport.read_pipe_token(T.tmp)
  T.eq("unreadable", kind, why)
  local file = T.tmp .. "/p.token"
  local f = assert(io.open(file, "wb"))
  f:write(TOKEN .. "\r\n")
  f:close()
  local kind, token = transport.read_pipe_token(file)
  T.eq("token", kind)
  T.eq(TOKEN, token)
  os.remove(file)
end)

T.test("tokens compare exactly; an empty expected token matches nothing", function()
  T.ok(transport.token_matches("abc", "abc"))
  T.ok(not transport.token_matches("abc", "abd"))
  T.ok(not transport.token_matches("abc", "abcd"))
  T.ok(not transport.token_matches("abc", nil))
  T.ok(not transport.token_matches("", ""))
end)

T.test("with a pipe token, the app's hello that carries it is answered, then everything else", function()
  local conn, sent = make(TOKEN)
  T.ok(not conn.authenticated)
  T.ok(not conn:notify("x/early", {}), "no notification goes out before the hello")
  conn:feed(hello(1, TOKEN))
  conn:feed('{"jsonrpc":"2.0","id":2,"method":"x/echo","params":{"v":1}}\n')
  T.ok(not conn.closed)
  T.eq(2, #sent)
  T.eq("neovim", sent[1].result.hostKind)
  T.eq(1, sent[2].result.v)
end)

--- Runs `fn` with refusals for the pipe's token told at their second attempt (no grace time), the plugin's memory of
--- refusals cleared before and after.
local function without_grace(fn)
  local grace = transport.TOKEN_REFUSAL_GRACE_MS
  transport.TOKEN_REFUSAL_GRACE_MS = 0
  transport.token_accepted()
  local ok, err = pcall(fn)
  transport.TOKEN_REFUSAL_GRACE_MS = grace
  transport.token_accepted()
  T.ok(ok, err)
end

T.test("a wrong or missing pipe token, or a request before the hello, closes unanswered; logged at the next attempt, once", function()
  config.setup({ log_level = vim.log.levels.OFF })
  without_grace(function()
    local from = #log.lines
    for _, line in ipairs({ hello(1, nil), hello(1, string.rep("b", 64)) }) do
      local conn, sent = make(TOKEN)
      conn:feed(line)
      T.ok(conn.closed)
      T.eq(0, #sent)
    end
    -- The first time is quiet: the app may still be writing its token.
    T.ok(not table.concat(lines_since(from), "\n"):find("Not connecting to the pipe", 1, true), vim.inspect(lines_since(from)))
    for _ = 1, 2 do
      make(TOKEN):feed(hello(1, string.rep("b", 64)))
    end
    local refused = vim.tbl_filter(function(l)
      return l:find("Not connecting to the pipe", 1, true) ~= nil
    end, lines_since(from))
    T.eq(1, #refused, vim.inspect(lines_since(from)))
    T.ok(refused[1]:find("WARN", 1, true), refused[1])

    for _ = 1, 2 do
      local conn, sent = make(TOKEN)
      conn:feed('{"jsonrpc":"2.0","id":7,"method":"x/echo","params":{"v":1}}\n' .. hello(1, TOKEN))
      T.ok(conn.closed)
      T.eq(0, #sent)
    end
    T.ok(table.concat(lines_since(from), "\n"):find("sent 'x/echo' before the app's hello", 1, true), vim.inspect(lines_since(from)))

    -- A hello with the token passes, and the next refusal is logged again (at its next attempt).
    local ok_conn = make(TOKEN)
    ok_conn:feed(hello(1, TOKEN))
    local before = #log.lines
    make(TOKEN):feed(hello(1, "wrong"))
    make(TOKEN):feed(hello(1, "wrong"))
    T.ok(table.concat(lines_since(before), "\n"):find("Not connecting to the pipe", 1, true))
  end)
  config.setup({})
end)

T.test("a hello without any token (an app older than the plugin) is refused and the user told once; a line that is not JSON is refused too", function()
  config.setup({ log_level = vim.log.levels.OFF })
  local notice = require("contrepoint.notice")
  local real_show = notice.show
  local shown = {}
  notice.show = function(text)
    shown[#shown + 1] = text
  end
  local ok, err = pcall(without_grace, function()
    for _ = 1, 3 do
      local conn, sent = make(TOKEN)
      conn:feed(hello(1, nil))
      T.ok(conn.closed)
      T.eq(0, #sent)
    end
    T.eq(1, #shown, vim.inspect(shown))
    T.ok(shown[1]:find("update or restart the Contrepoint app", 1, true), shown[1])

    local from = #log.lines
    for _ = 1, 2 do
      local conn, sent = make(TOKEN)
      conn:feed("not json\n" .. hello(1, TOKEN))
      T.ok(conn.closed)
      T.eq(0, #sent)
    end
    T.ok(table.concat(lines_since(from), "\n"):find("its first line was not a JSON object", 1, true), vim.inspect(lines_since(from)))
    T.eq(1, #shown, "a line that is not JSON is no old app")

    -- A hello with the token: on_auth runs before it is answered, and the next old app is told again.
    local authed = false
    local good = rpc.new(nil, {
      pipe_token = TOKEN,
      write = function() end,
      handlers = { ["editor/hello"] = function() T.ok(authed, "on_auth before the answer") return {} end },
      on_auth = function() authed = true end,
    })
    good:feed(hello(1, TOKEN))
    T.ok(authed and not good.closed)
    make(TOKEN):feed(hello(1, nil))
    T.eq(1, #shown, "quiet at the first attempt")
    make(TOKEN):feed(hello(1, nil))
    T.eq(2, #shown)
  end)
  notice.show = real_show
  config.setup({})
  T.ok(ok, err)
end)

T.test("a refusal for the token stays quiet until attempts meet it for the grace time; an attempt without one starts it again", function()
  config.setup({ log_level = vim.log.levels.OFF })
  local notice = require("contrepoint.notice")
  local real_show = notice.show
  local shown = {}
  notice.show = function(text)
    shown[#shown + 1] = text
  end
  -- The grace time runs on this clock, which only the test moves.
  local real_hrtime, now_ms = vim.uv.hrtime, 0
  vim.uv.hrtime = function()
    return now_ms * 1e6
  end
  local grace = transport.TOKEN_REFUSAL_GRACE_MS
  transport.token_accepted()
  local ok, err = pcall(function()
    -- Connected while the app was still writing its token: quiet, however often within the grace time.
    make(TOKEN):feed(hello(1, nil))
    make(TOKEN):feed(hello(1, nil))
    T.eq(0, #shown)
    -- No pipe on the next attempt (the app restarting): the next refusal starts quiet again.
    now_ms = now_ms + grace
    transport.token_not_refused()
    make(TOKEN):feed(hello(1, nil))
    T.eq(0, #shown)
    -- Met again after the grace time: told once.
    now_ms = now_ms + grace
    make(TOKEN):feed(hello(1, nil))
    T.eq(1, #shown, vim.inspect(shown))
    make(TOKEN):feed(hello(1, nil))
    T.eq(1, #shown)
  end)
  notice.show = real_show
  vim.uv.hrtime = real_hrtime
  transport.token_accepted()
  config.setup({})
  T.ok(ok, err)
end)

T.test("a line longer than MAX_AUTH_LINE before the hello closes the connection", function()
  local conn = make(TOKEN)
  conn:feed(string.rep("x", rpc.MAX_AUTH_LINE + 1))
  T.ok(conn.closed)
end)

T.test("without a pipe token (not Windows) the connection answers as before", function()
  local conn, sent = make(nil)
  T.ok(conn.authenticated)
  conn:feed(hello(1, nil))
  T.eq(1, #sent)
end)
