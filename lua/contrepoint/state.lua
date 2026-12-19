-- Shared session state: the app connection and what the next hello answers.
local M = {}

M.conn = nil ---@type contrepoint.Rpc|nil
M.hello_done = false
M.reason = "startup" ---@type "startup"|"command"
M.app = nil ---@type { appVersion: string|nil, protocolVersion: integer|nil, appPid: integer|nil }|nil
M.after_hello = {} ---@type fun()[]
M.user_disconnected = false
M.project = nil ---@type contrepoint.Project|nil The project the hello announced; the app keeps it until a reconnect.

--- True while the session's connection is open and not leaving (a leave's last line may still be on its way).
function M.connected()
  return M.conn ~= nil and not M.conn.closed and not M.conn.leaving
end

--- Sends a notification to the app once the session has started; false when there is none.
function M.notify(method, params)
  if not M.connected() or not M.hello_done then
    return false
  end
  return M.conn:notify(method, params)
end

return M
