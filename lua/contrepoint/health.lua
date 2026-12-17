-- :checkhealth contrepoint
local M = {}

function M.check()
  local health = vim.health
  local config = require("contrepoint.config")
  local transport = require("contrepoint.transport")
  local state = require("contrepoint.state")

  health.start("contrepoint.nvim")
  local v = vim.version()
  if vim.fn.has("nvim-0.10") == 1 then
    health.ok(string.format("Neovim %d.%d.%d", v.major, v.minor, v.patch))
  else
    health.error("Neovim 0.10 or later is required")
  end
  if not config.did_setup then
    health.info("setup() has not been called: defaults apply, and only :Contrepoint commands connect")
  end

  health.start("Connection")
  if config.is_wsl() then
    health.info("Transport: WSL (the plugin listens on 127.0.0.1; the Windows app connects)")
    if transport.is_listening() then
      health.ok(string.format("Listening on 127.0.0.1:%d", transport.port))
    else
      health.info("Not listening (run :Contrepoint connect)")
    end
    if transport.discovery_file then
      health.ok("Discovery file: " .. transport.discovery_file)
    end
    local dir = config.options.wsl_discovery_dir or transport.discovery_dir
    if not dir and vim.fn.executable("cmd.exe") == 1 then
      -- Resolve it now (bounded): checkhealth may block briefly.
      local done = false
      transport.resolve_discovery_dir(function(d)
        dir = d
        done = true
      end)
      vim.wait(5000, function()
        return done
      end, 50)
    end
    if not dir then
      health.error("The discovery folder could not be found: WSL interop (cmd.exe, wslpath) is needed")
    else
      local ok = vim.fn.isdirectory(dir) == 1 or vim.fn.mkdir(dir, "p") == 1
      local probe = dir .. "/.contrepoint-health-" .. vim.uv.os_getpid()
      local f = ok and io.open(probe, "w") or nil
      if f then
        f:close()
        os.remove(probe)
        health.ok("Discovery folder is writable: " .. dir)
      else
        health.error("Discovery folder is not writable: " .. dir)
      end
    end
    health.info("Needs WSL's localhost forwarding (the default; NAT or mirrored mode). Machines where it is off or "
      .. "blocked by a firewall policy are not supported.")
  else
    local path = transport.pipe_path()
    health.info("Transport: pipe " .. path)
    if config.is_windows() then
      health.info("Whether the app serves the pipe shows on connect")
    elseif transport.pipe_exists() then
      health.ok("The app's pipe exists")
    else
      health.warn("The app's pipe does not exist: the app is not running")
    end
  end
  if config.options.app_path and config.options.app_path ~= "" then
    health.info("app_path: " .. config.options.app_path)
  elseif config.is_windows() or not config.is_wsl() then
    local launcher = require("contrepoint.launcher")
    local found
    launcher.find(function(p)
      found = p
    end)
    if found then
      health.ok("App to start: " .. found)
    else
      health.warn("No installed app found to start: run :Contrepoint install, or set app_path")
    end
  end
  if state.connected() then
    health.ok(require("contrepoint").status())
  else
    health.info("Not connected")
  end

  health.start("Language servers")
  local missing = require("contrepoint.lsp").buffers_without_server()
  if #missing == 0 then
    health.ok("Every loaded file buffer has a server for symbols and references (or none is loaded)")
  else
    for _, m in ipairs(missing) do
      local what = {}
      if not m.symbols then
        what[#what + 1] = "documentSymbol"
      end
      if not m.references then
        what[#what + 1] = "references"
      end
      health.warn(string.format("%s: no server for %s (references from the app stay unresolved)",
        vim.fn.fnamemodify(m.name, ":~:."), table.concat(what, ", ")))
    end
  end

  health.start("Trash")
  local tool = require("contrepoint.trash").tool_name()
  if tool then
    health.ok("Trash: " .. tool)
  else
    health.warn("No trash tool (gio, trash-put, kioclient): files are never deleted, so the app's deletes fail")
  end

  health.start("Focus")
  local kind = require("contrepoint.focus").detect()
  if kind == "windows-terminal" then
    health.info("Windows Terminal: the app raises the window by its title; a tab cannot be selected")
  elseif kind then
    local cmds = { tmux = "tmux", wezterm = "wezterm", kitty = "kitty", iterm2 = "osascript" }
    if vim.fn.executable(cmds[kind]) == 1 then
      health.ok("Reveal: " .. kind)
    else
      health.warn("Reveal: " .. kind .. " detected but " .. cmds[kind] .. " is not on PATH")
    end
  else
    if vim.env.KITTY_WINDOW_ID and not vim.env.KITTY_LISTEN_ON then
      health.warn("kitty without remote control (KITTY_LISTEN_ON): the app can raise the window but not the tab")
    else
      health.info("No terminal multiplexer or supported terminal detected: the app raises the window only")
    end
  end
  if config.options.set_title then
    health.ok("The title carries the workspace marker while connected")
  else
    health.warn("set_title is off: the app may not find this window to focus")
  end
end

return M
