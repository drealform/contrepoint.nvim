---@class contrepoint.Config
---@field auto_connect boolean Connect on VimEnter when the app is reachable (reason "startup"); off by default: :Contrepoint connect starts and connects.
---@field app_path string|nil The app's executable; found under %LOCALAPPDATA%\Contrepoint on Windows when nil.
---@field start_app boolean Start the app when nothing serves the pipe on an explicit command.
---@field pipe_name string The app's editor pipe.
---@field set_title boolean Keep the workspace marker in the terminal title while connected.
---@field wsl "auto"|"on"|"off" Listen on TCP for the Windows app (auto: when running inside WSL).
---@field wsl_discovery_dir string|nil Where the WSL discovery file goes; %LOCALAPPDATA%\Contrepoint\wsl when nil.
---@field pipe_token_dir string|nil Windows: where the app keeps its editor pipe's token file; %LOCALAPPDATA%\Contrepoint\pipe when nil (an isolated app: <profile root>\Contrepoint\pipe).
---@field reconnect_interval_ms integer Retry the pipe this often while auto-connecting (0: never).
---@field connect_timeout_ms integer How long an explicit connect waits for a started app.
---@field lsp_timeout_ms integer How long one language server request may take.
---@field log_level integer Messages at this level and above are shown with vim.notify.
---@field app_build "godot"|"wpf"|"terminal" The build :Contrepoint install downloads ("wpf": Windows only); "terminal": start the terminal program that comes with either app, in a split.
---@field keys table|false The keys the app names in its hints ({ paste, save, delete }); false: the app's OS defaults.
---@field root string|fun():string|nil|nil The project folder, or a function returning it (nil: Neovim's folder, see workspace.lua).

local M = {}

---@type contrepoint.Config
M.defaults = {
  auto_connect = false,
  app_path = nil,
  start_app = true,
  pipe_name = "ContrepointEditor",
  set_title = true,
  wsl = "auto",
  wsl_discovery_dir = nil,
  pipe_token_dir = nil,
  reconnect_interval_ms = 5000,
  connect_timeout_ms = 20000,
  lsp_timeout_ms = 10000,
  log_level = vim.log.levels.WARN,
  keys = { paste = "p", save = ":w", delete = "d" },
  app_build = "godot",
  root = nil,
}

---@type contrepoint.Config
M.options = vim.deepcopy(M.defaults)

M.did_setup = false

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  M.did_setup = true
end

function M.is_windows()
  return vim.fn.has("win32") == 1
end

function M.is_mac()
  return vim.fn.has("mac") == 1
end

--- True when the plugin listens on TCP for the Windows app instead of connecting to a pipe.
function M.is_wsl()
  local mode = M.options.wsl
  if mode == "on" then
    return true
  end
  if mode == "off" then
    return false
  end
  local distro = vim.env.WSL_DISTRO_NAME
  return distro ~= nil and distro ~= ""
end

return M
