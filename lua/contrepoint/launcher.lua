-- Finds and starts an installed app. Never downloads anything: :Contrepoint install does (contrepoint.install).
local config = require("contrepoint.config")
local log = require("contrepoint.log")

local M = {}

local EXES = { "Contrepoint.Godot.exe", "Contrepoint.Wpf.exe" }

local function version_key(s)
  local parts = {}
  for n in tostring(s):gmatch("%d+") do
    parts[#parts + 1] = tonumber(n)
  end
  return parts
end

local function version_newer(a, b)
  local ka, kb = version_key(a), version_key(b)
  for i = 1, math.max(#ka, #kb) do
    local x, y = ka[i] or -1, kb[i] or -1
    if x ~= y then
      return x > y
    end
  end
  return false
end

--- The programs in the versions under `app_roots` (folders holding one folder per version), newest version first, the
--- Godot app before the WPF one. A version folder holds the program itself or one folder per build (the editors'
--- downloads: <version>/<kind>-<platform>/, possibly with the archive's own folder inside).
function M.programs_in(app_roots, platform)
  local install = require("contrepoint.install")
  local found = {}
  for _, root in ipairs(app_roots) do
    for _, version_dir in ipairs(vim.fn.glob(root .. "/*", false, true)) do
      if vim.fn.isdirectory(version_dir) == 1 then
        local version = vim.fs.basename(version_dir)
        local programs = {}
        -- the old flat layout: the exes lying right in the version folder
        for _, exe in ipairs(EXES) do
          if vim.uv.fs_stat(version_dir .. "/" .. exe) then
            programs[#programs + 1] = version_dir .. "/" .. exe
          end
        end
        -- one folder per build
        for _, b in ipairs(vim.fn.glob(version_dir .. "/*", false, true)) do
          -- Not an install's leftovers: a half-unpacked <build>.partial, or a <build>.old<hex> that could not be removed.
          local name = vim.fs.basename(b)
          local leftover = name:match("%.partial$") or name:match("%.old%x*$")
          if not leftover and vim.fn.isdirectory(b) == 1 then
            programs[#programs + 1] = install.find_program(b, platform, 2)
          end
        end
        for _, program in pairs(programs) do
          found[#found + 1] = { path = program, version = version, rank = vim.fs.basename(program) == EXES[2] and 2 or 1 }
        end
      end
    end
  end
  table.sort(found, function(a, b)
    if a.version ~= b.version then
      return version_newer(a.version, b.version)
    end
    return a.rank < b.rank
  end)
  return vim.tbl_map(function(f)
    return f.path
  end, found)
end

--- Candidate Windows programs under `local_app_data` (as this Neovim sees it): every Contrepoint\<editor>\app folder
--- (Neovim's installs, the Visual Studio extension's downloads).
function M.candidates(local_app_data)
  local base = local_app_data:gsub("[/\\]+$", "")
  return M.programs_in(vim.fn.glob(base .. "/Contrepoint/*/app", false, true), "win-x64")
end

--- The app to start: `cb(path_or_nil)`.
function M.find(cb)
  if config.options.app_path and config.options.app_path ~= "" then
    cb(config.options.app_path)
    return
  end
  if config.is_windows() then
    local lad = vim.env.LOCALAPPDATA
    cb(lad and M.candidates(lad)[1] or nil)
    return
  end
  if config.is_wsl() then
    require("contrepoint.transport").resolve_local_app_data(function(lad)
      cb(lad and M.candidates(lad)[1] or nil)
    end)
    return
  end
  local platform = require("contrepoint.install").platform()
  cb(platform and M.programs_in({ vim.fn.stdpath("data") .. "/contrepoint/app" }, platform)[1] or nil)
end

--- Starts the app detached; true when it was started.
function M.start(path)
  if not path or vim.fn.executable(path) ~= 1 and vim.uv.fs_stat(path) == nil then
    log.warn("The app was not found at %s", tostring(path))
    return false
  end
  local handle, pid_or_err
  handle, pid_or_err = vim.uv.spawn(path, {
    args = {},
    detached = true,
    hide = false,
    stdio = { nil, nil, nil },
    cwd = vim.fs.dirname(path),
  }, function()
    -- The process handle is ours to close once the app exits.
    if handle and not handle:is_closing() then
      handle:close()
    end
  end)
  if not handle then
    log.warn("Could not start %s: %s", path, tostring(pid_or_err))
    return false
  end
  handle:unref()
  log.info("Started %s (pid %s)", path, tostring(pid_or_err))
  return true
end

return M
