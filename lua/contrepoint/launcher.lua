-- Finds and starts an installed app. Never downloads anything: :Contrepoint install does (contrepoint.install).
local config = require("contrepoint.config")
local log = require("contrepoint.log")

local M = {}

local EXES = { "Contrepoint.Godot.exe", "Contrepoint.Wpf.exe" }

--- The programs in the versions under `app_roots` (folders holding one folder per version), newest version first, the
--- Godot app before the WPF one, an earlier root before a later one. A version folder holds the program itself or one
--- folder per build (the editors' downloads: <version>/<kind>-<platform>/, possibly with the archive's own folder inside).
function M.programs_in(app_roots, platform)
  local install = require("contrepoint.install")
  local found = {}
  for order, root in ipairs(app_roots) do
    for _, version_dir in ipairs(vim.fn.glob(root .. "/*", true, true)) do
      if vim.fn.isdirectory(version_dir) == 1 and install.is_version(vim.fs.basename(version_dir)) then
        local version = vim.fs.basename(version_dir)
        local programs = {}
        -- the old flat layout: the exes lying right in the version folder
        for _, exe in ipairs(EXES) do
          if vim.uv.fs_stat(version_dir .. "/" .. exe) then
            programs[#programs + 1] = version_dir .. "/" .. exe
          end
        end
        -- one folder per build
        for _, b in ipairs(vim.fn.glob(version_dir .. "/*", true, true)) do
          -- A build is <kind>-<platform>, with no dot: an editor's leftovers (a half-unpacked <build>.partial-x or
          -- .partial-x, a <build>.old<hex> that could not be removed) have one.
          local leftover = vim.fs.basename(b):find(".", 1, true)
          if not leftover and vim.fn.isdirectory(b) == 1 then
            programs[#programs + 1] = install.find_program(b, platform, 2)
          end
        end
        for _, program in pairs(programs) do
          found[#found + 1] = { path = program, version = version, rank = vim.fs.basename(program) == EXES[2] and 2 or 1, order = order }
        end
      end
    end
  end
  table.sort(found, function(a, b)
    local newer = install.compare_versions(a.version, b.version)
    if newer ~= 0 then
      return newer > 0
    end
    if a.rank ~= b.rank then
      return a.rank < b.rank
    end
    return a.order < b.order
  end)
  return vim.tbl_map(function(f)
    return f.path
  end, found)
end

--- Candidate Windows programs under `local_app_data` (as this Neovim sees it): the folder every editor shares,
--- Contrepoint\app, then every Contrepoint\<editor>\app folder of before (Neovim's installs up to 0.1.2, the Visual
--- Studio extension's downloads up to 1.0.2).
function M.candidates(local_app_data)
  local base = local_app_data:gsub("[/\\]+$", "")
  local roots = { base .. "/Contrepoint/app" }
  vim.list_extend(roots, vim.fn.glob(base .. "/Contrepoint/*/app", true, true))
  return M.programs_in(roots, "win-x64")
end

--- The app to start: `cb(path_or_nil)`.
function M.find(cb)
  if config.options.app_path and config.options.app_path ~= "" then
    cb(config.options.app_path)
    return
  end
  if config.is_windows() then
    local lad = vim.env.LOCALAPPDATA
    cb((lad and lad ~= "") and M.candidates(lad)[1] or nil)
    return
  end
  if config.is_wsl() then
    require("contrepoint.transport").resolve_local_app_data(function(lad)
      cb(lad and M.candidates(lad)[1] or nil)
    end)
    return
  end
  local install = require("contrepoint.install")
  local platform = install.platform()
  cb(platform and M.programs_in({ install.unix_shared_root() .. "/app", vim.fn.stdpath("data") .. "/contrepoint/app" }, platform)[1] or nil)
end

--- The program to start for `path`: when it lies in an installed version (<root>/app/<version>/... where <root> is the
--- shared folder or an editor's own one, install.is_app_root), a build in this plugin's own folder of 0.1.2 and before
--- is started from the shared folder when that holds the program, else first moved into it (kept where it is when it
--- cannot be moved, or a shared build folder without the program is in the way), and the version folder it starts
--- from is marked as used, so no editor removes it. Any other path is left alone.
function M.prepare(path)
  local install = require("contrepoint.install")
  local parts = vim.split((path:gsub("\\", "/")), "/", { plain = true })
  for i = #parts - 1, 3, -1 do
    if parts[i - 1]:lower() == "app" and install.is_version(parts[i]) then
      local root = table.concat(parts, "/", 1, i - 2)
      if not install.is_app_root(root) then
        return path
      end
      local version_dir = table.concat(parts, "/", 1, i)
      local shared = install.shared_for_own(root)
      if shared and i + 1 < #parts then
        local rest = table.concat(parts, "/", i + 2)
        local build = install.adopt(root, shared, parts[i], parts[i + 1], function(folder)
          return vim.uv.fs_stat(folder .. "/" .. rest) ~= nil
        end)
        if build and build ~= version_dir .. "/" .. parts[i + 1] then
          path = build .. "/" .. rest
          version_dir = vim.fs.dirname(build)
        end
      end
      install.mark_used(version_dir)
      return path
    end
  end
  return path
end

--- Starts the app detached; true when it was started.
function M.start(path)
  if not path or vim.fn.executable(path) ~= 1 and vim.uv.fs_stat(path) == nil then
    log.warn("The app was not found at %s", tostring(path))
    return false
  end
  path = M.prepare(path)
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
