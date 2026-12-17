-- JSON-RPC 2.0 over a libuv stream, one JSON object per line. Everything after the read callback runs on the main
-- loop (vim.schedule keeps chunks in order), so handlers may call the Neovim API.
local log = require("contrepoint.log")

local M = {}

M.METHOD_NOT_FOUND = -32601
M.INVALID_PARAMS = -32602
M.INTERNAL_ERROR = -32603

--- Returned by a handler that answers later through its `reply` callback.
M.ASYNC = setmetatable({}, { __tostring = function() return "contrepoint.rpc.ASYNC" end })

local error_mt = {}

--- An error a handler raises with error(); answered with its code and message.
function M.error(code, message)
  return setmetatable({ code = code, message = message }, error_mt)
end

function M.invalid_params(message)
  return M.error(M.INVALID_PARAMS, message)
end

local decode_opts = { luanil = { object = true, array = true } }

---@class contrepoint.Rpc
---@field stream uv.uv_stream_t|nil
---@field handlers table<string, fun(params: table, reply: fun(result: any, err: table|nil), conn: contrepoint.Rpc): any>
---@field notifications table<string, fun(params: table, conn: contrepoint.Rpc)>
local Rpc = {}
Rpc.__index = Rpc

---@param opts { handlers?: table, notifications?: table, auth_token?: string, on_close?: fun(conn: contrepoint.Rpc, reason: string), on_auth?: fun(conn: contrepoint.Rpc), write?: fun(data: string) }
function M.new(stream, opts)
  opts = opts or {}
  local self = setmetatable({
    stream = stream,
    handlers = opts.handlers or {},
    notifications = opts.notifications or {},
    auth_token = opts.auth_token,
    authenticated = opts.auth_token == nil,
    on_close = opts.on_close,
    on_auth = opts.on_auth,
    write_fn = opts.write,
    parts = {}, -- the pieces of the line not yet ended
    parts_len = 0,
    closed = false,
    next_id = 1,
    pending = {},
  }, Rpc)
  return self
end

--- Starts reading the stream.
function Rpc:start()
  if not self.stream then
    return
  end
  self.stream:read_start(function(err, chunk)
    vim.schedule(function()
      if self.closed then
        return
      end
      if err then
        self:close("read error: " .. tostring(err))
      elseif chunk == nil then
        self:close("closed by the other side")
      else
        self:feed(chunk)
      end
    end)
  end)
end

--- The longest line taken. Before editor/auth a line is the token's (about 100 bytes): anything longer than
--- MAX_AUTH_LINE closes the connection, so an unauthenticated peer cannot fill the memory. After it, lines carry
--- code (setClipboard, applyEdit), far below MAX_LINE.
M.MAX_AUTH_LINE = 4096
M.MAX_LINE = 64 * 1024 * 1024

--- Feeds received bytes: complete lines are handled, a partial line waits for the rest. A partial line is kept as
--- pieces, joined once its end arrives: appending each chunk to one string would copy the line again every time.
function Rpc:feed(chunk)
  local start = 1
  while not self.closed do
    local limit = self.authenticated and M.MAX_LINE or M.MAX_AUTH_LINE
    local nl = chunk:find("\n", start, true)
    local piece = chunk:sub(start, nl and nl - 1 or nil)
    if #piece > 0 then
      self.parts[#self.parts + 1] = piece
      self.parts_len = self.parts_len + #piece
    end
    if self.parts_len > limit then
      log.warn("Closed a connection whose line passed %d bytes", limit)
      self:close("a line longer than " .. limit .. " bytes")
      return
    end
    if not nl then
      return
    end
    start = nl + 1
    local line = table.concat(self.parts)
    self.parts, self.parts_len = {}, 0
    if line:sub(-1) == "\r" then
      line = line:sub(1, -2)
    end
    if line:match("%S") then
      self:_on_line(line)
    end
  end
end

function Rpc:_on_line(line)
  local ok, msg = pcall(vim.json.decode, line, decode_opts)
  if not ok or type(msg) ~= "table" then
    log.warn("Ignored a line that is not a JSON object: %s", line:sub(1, 200))
    if not self.authenticated then
      self:close("the first line was not editor/auth")
    end
    return
  end

  if not self.authenticated then
    local params = type(msg.params) == "table" and msg.params or {}
    if msg.method == "editor/auth" and msg.id == nil and type(params.token) == "string"
      and params.token == self.auth_token then
      self.authenticated = true
      log.debug("App authenticated")
      if self.on_auth then
        self.on_auth(self)
      end
    else
      log.warn("Closed a connection that did not start with the right editor/auth token")
      self:close("authentication failed")
    end
    return
  end

  if msg.method ~= nil then
    if msg.id ~= nil then
      self:_on_request(msg)
    else
      self:_on_notification(msg)
    end
  elseif msg.id ~= nil then
    local cb = self.pending[msg.id]
    self.pending[msg.id] = nil
    if cb then
      cb(msg.error, msg.result)
    end
  end
end

function Rpc:_on_notification(msg)
  if msg.method == "editor/auth" then
    return -- already authenticated (or a native pipe): nothing to do
  end
  local handler = self.notifications[msg.method]
  if not handler then
    log.debug("Unhandled notification %s", tostring(msg.method))
    return
  end
  local ok, err = pcall(handler, type(msg.params) == "table" and msg.params or {}, self)
  if not ok then
    log.error("Notification %s failed: %s", msg.method, tostring(err))
  end
end

function Rpc:_on_request(msg)
  local id, method = msg.id, msg.method
  local answered = false
  local function reply(result, err)
    if answered then
      return
    end
    answered = true
    if err then
      self:_send({ jsonrpc = "2.0", id = id, error = { code = err.code or M.INTERNAL_ERROR, message = err.message or "failed" } })
    else
      self:_send({ jsonrpc = "2.0", id = id, result = result == nil and vim.NIL or result })
    end
  end

  local handler = self.handlers[method]
  if not handler then
    reply(nil, { code = M.METHOD_NOT_FOUND, message = "Unknown method: " .. tostring(method) })
    return
  end
  local params = msg.params
  if params == nil then
    params = {}
  elseif type(params) ~= "table" then
    reply(nil, { code = M.INVALID_PARAMS, message = "params must be an object" })
    return
  end
  local ok, result = xpcall(handler, function(e)
    if getmetatable(e) == error_mt then
      return e
    end
    return { code = M.INTERNAL_ERROR, message = tostring(e), trace = debug.traceback() }
  end, params, reply, self)
  if not ok then
    if result.trace then
      log.error("%s failed: %s\n%s", method, result.message, result.trace)
    end
    reply(nil, result)
  elseif result ~= M.ASYNC then
    reply(result)
  end
end

function Rpc:_send(obj)
  if self.closed then
    return false
  end
  local ok, data = pcall(vim.json.encode, obj)
  if not ok then
    log.error("Could not encode a message: %s", tostring(data))
    if obj.id ~= nil and obj.method == nil then
      data = vim.json.encode({ jsonrpc = "2.0", id = obj.id, error = { code = M.INTERNAL_ERROR, message = "Could not encode the result" } })
    else
      return false
    end
  end
  data = data .. "\n"
  if self.write_fn then
    self.write_fn(data)
    return true
  end
  if not self.stream then
    return false
  end
  local wok, werr = pcall(self.stream.write, self.stream, data)
  if not wok then
    log.warn("Write failed: %s", tostring(werr))
    return false
  end
  return true
end

--- Sends a notification (params omitted when nil).
function Rpc:notify(method, params)
  if not self.authenticated then
    return false
  end
  return self:_send({ jsonrpc = "2.0", method = method, params = params })
end

--- Sends a request; `cb(err, result)` gets the answer.
function Rpc:request(method, params, cb)
  local id = self.next_id
  self.next_id = id + 1
  self.pending[id] = cb
  return self:_send({ jsonrpc = "2.0", id = id, method = method, params = params })
end

function Rpc:close(reason)
  if self.closed then
    return
  end
  self.closed = true
  self.parts, self.parts_len = {}, 0
  if self.stream and not self.stream:is_closing() then
    pcall(self.stream.read_stop, self.stream)
    self.stream:close()
  end
  for id, cb in pairs(self.pending) do
    self.pending[id] = nil
    pcall(cb, { code = M.INTERNAL_ERROR, message = "connection closed" }, nil)
  end
  log.info("Connection closed: %s", reason or "")
  if self.on_close then
    self.on_close(self, reason)
  end
end

return M
