-- Moves a file to the system's trash. Never deletes for good: with no trash tool the file stays.
local config = require("contrepoint.config")
local paths = require("contrepoint.paths")
local log = require("contrepoint.log")

local M = {}

local PS_SCRIPT = "Add-Type -AssemblyName Microsoft.VisualBasic; "
  .. "[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($env:CONTREPOINT_TRASH_PATH, 'OnlyErrorDialogs', 'SendToRecycleBin')"

local OSA_SCRIPT = {
  "on run argv",
  'tell application "Finder" to delete POSIX file (item 1 of argv)',
  "end run",
}

local function in_wsl()
  return vim.env.WSL_DISTRO_NAME ~= nil and vim.env.WSL_DISTRO_NAME ~= ""
end

--- A file on a Windows drive seen from WSL (/mnt/c/...) as its Windows path, or nil.
function M.windows_path_from_wsl(path)
  if not in_wsl() or not path:match("^/mnt/%a/") or vim.fn.executable("wslpath") ~= 1 then
    return nil
  end
  local ok, res = pcall(function()
    return vim.system({ "wslpath", "-w", path }, { text = true }):wait(3000)
  end)
  if not ok or res.code ~= 0 then
    return nil
  end
  local win = vim.trim(res.stdout or "")
  return win ~= "" and win or nil
end

--- As windows_path_from_wsl, without holding the editor: `cb(win_path or nil)` runs on the main loop.
function M.windows_path_from_wsl_async(path, cb)
  if not in_wsl() or not path:match("^/mnt/%a/") or vim.fn.executable("wslpath") ~= 1 then
    cb(nil)
    return
  end
  local ok = pcall(vim.system, { "wslpath", "-w", path }, { text = true, timeout = 3000 }, function(res)
    vim.schedule(function()
      local win = res.code == 0 and vim.trim(res.stdout or "") or ""
      cb(win ~= "" and win or nil)
    end)
  end)
  if not ok then
    cb(nil)
  end
end

--- The command that trashes `path` on this system: { cmd = argv, env = table|nil, name = string }, or nil. From WSL,
--- `win_path` is the file's Windows path when the caller already has it (else it is asked for, which waits).
function M.command(path, win_path)
  if config.is_windows() then
    local ps = vim.fn.executable("powershell.exe") == 1 and "powershell.exe"
      or (vim.fn.executable("powershell") == 1 and "powershell" or nil)
    if ps then
      return { name = "PowerShell (Recycle Bin)", cmd = { ps, "-NoProfile", "-NonInteractive", "-Command", PS_SCRIPT },
        env = { CONTREPOINT_TRASH_PATH = path } }
    end
    return nil
  end
  -- From WSL, a file on a Windows drive goes to the Windows Recycle Bin (Linux tools refuse or misplace it).
  if in_wsl() and path:match("^/mnt/%a/") and vim.fn.executable("powershell.exe") == 1 then
    local win = win_path or M.windows_path_from_wsl(path)
    if win then
      local wslenv = vim.env.WSLENV
      return { name = "PowerShell (Windows Recycle Bin)",
        cmd = { "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", PS_SCRIPT },
        env = { CONTREPOINT_TRASH_PATH = win,
          WSLENV = (wslenv and wslenv ~= "") and (wslenv .. ":CONTREPOINT_TRASH_PATH") or "CONTREPOINT_TRASH_PATH" } }
    end
  end
  if config.is_mac() then
    if vim.fn.executable("/usr/bin/trash") == 1 then
      return { name = "/usr/bin/trash", cmd = { "/usr/bin/trash", path } }
    end
    if vim.fn.executable("osascript") == 1 then
      local cmd = { "osascript" }
      for _, l in ipairs(OSA_SCRIPT) do
        vim.list_extend(cmd, { "-e", l })
      end
      cmd[#cmd + 1] = path
      return { name = "Finder (osascript)", cmd = cmd }
    end
    return nil
  end
  if vim.fn.executable("gio") == 1 then
    return { name = "gio trash", cmd = { "gio", "trash", path } }
  end
  if vim.fn.executable("trash-put") == 1 then
    return { name = "trash-put", cmd = { "trash-put", path } }
  end
  for _, kio in ipairs({ "kioclient6", "kioclient5" }) do
    if vim.fn.executable(kio) == 1 then
      return { name = kio, cmd = { kio, "move", path, "trash:/" } }
    end
  end
  return nil
end

--- The trash tool's name, or nil when none is available.
function M.tool_name()
  local c = M.command("x")
  return c and c.name or nil
end

--- The trashing itself, once a WSL file's Windows path is known (`win`, or nil).
local function trash_now(file_path, abs, native, win, cb)
  local buf = paths.find_buffer(file_path, false)
  if buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified then
    cb(false)
    return
  end
  local command = M.command(native, win)
  if not command then
    log.warn("No trash tool found; %s was left in place", file_path)
    cb(false)
    return
  end
  -- lstat: a link is trashed itself, even one whose target is gone.
  if vim.uv.fs_lstat(abs) == nil then
    cb(false)
    return
  end
  if buf then
    -- The modified check and the close run in this same main-loop step.
    local ok, err = pcall(vim.api.nvim_buf_delete, buf, { force = false })
    if not ok then
      log.warn("Could not close %s: %s", file_path, tostring(err))
      cb(false)
      return
    end
  end
  local env = nil
  if command.env then
    env = command.env
  end
  local ok, err = pcall(vim.system, command.cmd, { env = env, text = true, timeout = 30000 }, function(res)
    vim.schedule(function()
      local gone = vim.uv.fs_lstat(abs) == nil
      if res.code ~= 0 or not gone then
        log.warn("%s could not trash %s: %s", command.name, file_path, (res.stderr or ""):sub(1, 300))
      end
      cb(res.code == 0 and gone)
    end)
  end)
  if not ok then
    log.warn("Could not run %s: %s", command.name, tostring(err))
    cb(false)
  end
end

--- Closes the file's buffer and moves the file to the trash; `cb(ok)` runs on the main loop. Returns false (nothing
--- closed or deleted) when the buffer has unsaved changes or no trash tool exists. From WSL, the Windows path of a file
--- on a Windows drive is asked for first, in the background, so the editor never waits on it.
function M.move_to_trash(file_path, cb)
  local abs = paths.normalize(file_path)
  local native = config.is_windows() and (abs:gsub("/", "\\")) or abs
  M.windows_path_from_wsl_async(native, function(win)
    trash_now(file_path, abs, native, win, cb)
  end)
end

return M
