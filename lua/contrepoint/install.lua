-- :Contrepoint install: downloads the app from the project's newest GitHub release, as the VS Code and Visual Studio
-- extensions do. It reads the release's contrepoint-manifest.json, picks the build for this system, asks before
-- downloading, checks the file's SHA-256 against the manifest and unpacks it under <root>/app/<version>/<build>/,
-- where the launcher finds it. Only on the user's command: nothing downloads on its own.
local config = require("contrepoint.config")
local log = require("contrepoint.log")

local M = {}

M.DEFAULT_BASE_URL = "https://github.com/drealform/contrepoint/releases/download"
M.MANIFEST_NAME = "contrepoint-manifest.json"
--- Replaces the release address (tests against a local fake release), as for the VS Code extension.
M.BASE_URL_ENV = "WB_RELEASE_BASE_URL"

local function notify(msg, level)
  vim.schedule(function()
    vim.notify("Contrepoint: " .. msg, level or vim.log.levels.INFO)
  end)
end

-- ---------------------------------------------------------------------------------------------------------------
-- The release (pure: tested on its own)
-- ---------------------------------------------------------------------------------------------------------------

--- The releases' download address: ".../releases/download".
function M.base_url()
  local env = vim.env[M.BASE_URL_ENV]
  local base = (env and vim.trim(env) ~= "") and vim.trim(env) or M.DEFAULT_BASE_URL
  return (base:gsub("/+$", ""))
end

--- The newest release's manifest: GitHub serves it at .../releases/latest/download/<name>.
function M.latest_manifest_url(base)
  return (base:gsub("/download$", "")) .. "/latest/download/" .. M.MANIFEST_NAME
end

--- A release file's link, built from the release address and never taken from the manifest, so a manifest can only
--- point at files of the release it came from.
function M.file_url(base, version, name)
  local encoded = name:gsub("[^%w%-%._~]", function(c)
    return string.format("%%%02X", c:byte())
  end)
  return string.format("%s/v%s/%s", base, version, encoded)
end

--- HTTPS, or plain HTTP to this machine only (tests). The address part may hold only a host and a port: a user part
--- (http://localhost@elsewhere) would send the request elsewhere, and spaces or control characters have no place.
function M.is_allowed_url(url)
  if type(url) ~= "string" or url:find("[%s%c\\]") then
    return false
  end
  local scheme, authority = url:match("^(https?)://([^/?#]+)")
  if not scheme or not authority:match("^[%w%.%-]+$") and not authority:match("^[%w%.%-]+:%d+$")
    and not authority:match("^%[[%x:]+%]$") and not authority:match("^%[[%x:]+%]:%d+$") then
    return false
  end
  if scheme == "https" then
    return true
  end
  local host = authority:gsub(":%d+$", "")
  return host == "127.0.0.1" or host == "localhost" or host == "[::1]"
end

--- curl's arguments for `url`: only the address's own scheme (HTTPS, or HTTP to this machine), redirects included; a
--- connection that does not open in 20 s, or a transfer slower than 1 KB/s for a minute, fails; at most `max_bytes`.
function M.curl_args(url, max_bytes, extra)
  local proto = url:match("^https://") and "=https" or "=http,https"
  local args = {
    "curl", "-fL", "--retry", "2", "--silent", "--show-error",
    "--proto", proto, "--proto-redir", "=https",
    "--connect-timeout", "20", "--speed-limit", "1024", "--speed-time", "60",
    "--max-filesize", tostring(max_bytes),
  }
  vim.list_extend(args, extra or {})
  args[#args + 1] = url
  return args
end

--- The manifest, or nil and why it is not one.
function M.parse_manifest(text)
  local clean = (text or ""):gsub("^\239\187\191", "")
  local ok, data = pcall(vim.json.decode, clean)
  if not ok or type(data) ~= "table" then
    return nil, "the release manifest is not valid JSON"
  end
  if data.schema ~= 1 then
    return nil, "the release manifest has an unknown schema (" .. tostring(data.schema) .. ")"
  end
  if type(data.version) ~= "string" or not data.version:match("^%d+%.%d+%.%d+[%w%.%-]*$") then
    return nil, "the release manifest has no version"
  end
  if type(data.files) ~= "table" then
    return nil, "the release manifest lists no files"
  end
  for _, f in ipairs(data.files) do
    if type(f) ~= "table" or type(f.name) ~= "string" or f.name == "" or f.name:find("[/\\]") or f.name:find("..", 1, true) then
      return nil, "the release manifest has a bad file name (" .. tostring(type(f) == "table" and f.name) .. ")"
    end
    if type(f.sha256) ~= "string" or not f.sha256:match("^" .. string.rep("[0-9a-f]", 64) .. "$") then
      return nil, "the release manifest has a bad SHA-256 for " .. f.name
    end
    if type(f.size) ~= "number" or f.size <= 0 then
      return nil, "the release manifest has a bad size for " .. f.name
    end
    if type(f.kind) ~= "string" or type(f.platform) ~= "string" then
      return nil, "the release manifest does not say what " .. f.name .. " is"
    end
  end
  return data
end

--- The platform name the release uses for this system; WSL gets the Windows build (the app runs on Windows). Nil
--- where no app is built (32-bit or Arm Windows and Linux).
function M.platform()
  if config.is_windows() or config.is_wsl() then
    return "win-x64"
  end
  if config.is_mac() then
    return "macos"
  end
  local machine = vim.uv.os_uname().machine
  if vim.fn.has("linux") == 1 and (machine == "x86_64" or machine == "amd64") then
    return "linux-x64"
  end
  return nil
end

--- The release file for this system: the Godot app, or on Windows the WPF app (.NET included) when asked for.
function M.select_file(manifest, platform, build)
  local kind = (build == "wpf" and platform == "win-x64") and "app-wpf" or "app-godot"
  for _, f in ipairs(manifest.files) do
    if f.kind == kind and f.platform == platform then
      return f
    end
  end
  return nil
end

function M.describe(file)
  local mb = string.format("%.1f MB", file.size / 1048576)
  if file.kind == "app-wpf" then
    return "the Windows app (WPF, .NET included), " .. mb
  end
  return "the cross-platform app (Godot), " .. mb
end

--- Where one version and build is kept unpacked.
function M.install_folder(root, version, file)
  return string.format("%s/app/%s/%s-%s", root, version, file.kind, file.platform)
end

local PROGRAMS = { "Contrepoint.Godot.exe", "Contrepoint.Wpf.exe" }

--- The program to start inside an unpacked build, searched to `depth` folders (the archive layout is not assumed): the
--- Godot or WPF exe for Windows, the .x86_64 binary for Linux, the one file in Contents/MacOS of the .app for macOS.
function M.find_program(folder, platform, depth)
  depth = depth or 2
  local function walk(dir, d)
    local handle = vim.uv.fs_scandir(dir)
    if not handle then
      return nil
    end
    local dirs = {}
    while true do
      local name, kind = vim.uv.fs_scandir_next(handle)
      if not name then
        break
      end
      local full = dir .. "/" .. name
      if kind == "directory" then
        if platform == "macos" and name:match("%.app$") then
          local inner = vim.uv.fs_scandir(full .. "/Contents/MacOS")
          local program = inner and vim.uv.fs_scandir_next(inner)
          if program then
            return full .. "/Contents/MacOS/" .. program
          end
        end
        dirs[#dirs + 1] = full
      elseif platform == "win-x64" and vim.tbl_contains(PROGRAMS, name) then
        return full
      elseif platform == "linux-x64" and name:match("%.x86_64$") then
        return full
      end
    end
    if d > 0 then
      table.sort(dirs)
      for _, sub in ipairs(dirs) do
        local found = walk(sub, d - 1)
        if found then
          return found
        end
      end
    end
    return nil
  end
  return walk(folder, depth)
end

-- ---------------------------------------------------------------------------------------------------------------
-- The install
-- ---------------------------------------------------------------------------------------------------------------

--- `cb(root_or_nil, err)`: %LOCALAPPDATA%\Contrepoint\Neovim on Windows (and from WSL, the Windows one, where the
--- Windows app has to be), Neovim's data folder elsewhere.
function M.root(cb)
  if config.is_windows() then
    local lad = vim.env.LOCALAPPDATA
    if lad then
      cb((lad:gsub("\\", "/")) .. "/Contrepoint/Neovim")
    else
      cb(nil, "%LOCALAPPDATA% is not set")
    end
  elseif config.is_wsl() then
    require("contrepoint.transport").resolve_local_app_data(function(lad, err)
      cb(lad and (lad .. "/Contrepoint/Neovim") or nil, err)
    end)
  else
    cb(vim.fn.stdpath("data") .. "/contrepoint")
  end
end

local function run(cmd, opts, cb)
  local ok, err = pcall(vim.system, cmd, opts or {}, function(res)
    vim.schedule(function()
      cb(res)
    end)
  end)
  if not ok then
    cb({ code = -1, stdout = "", stderr = tostring(err) })
  end
end

--- `cb(hex_or_nil, err)`: the file's SHA-256 from the system's own tool.
function M.sha256(path, cb)
  local cmd
  if config.is_windows() then
    cmd = { "certutil", "-hashfile", path, "SHA256" }
  elseif vim.fn.executable("sha256sum") == 1 then
    cmd = { "sha256sum", path }
  elseif vim.fn.executable("shasum") == 1 then
    cmd = { "shasum", "-a", "256", path }
  else
    cb(nil, "no SHA-256 tool (sha256sum, shasum) was found")
    return
  end
  run(cmd, { text = true }, function(res)
    -- certutil prints the hash on a line of its own (older versions with spaces); sha256sum and shasum print it first.
    local hex
    if res.code == 0 then
      for line in (res.stdout or ""):gmatch("[^\r\n]+") do
        hex = line:lower():gsub("%s", ""):match("^(" .. string.rep("%x", 64) .. ")")
        if hex then
          break
        end
      end
    end
    if hex then
      cb(hex)
    else
      cb(nil, "could not hash the file: " .. vim.trim(res.stderr or ""))
    end
  end)
end

--- `cb(ok, err)`: unpacks `archive` into `folder` with the system's own tool.
function M.unpack(archive, folder, cb)
  vim.fn.mkdir(folder, "p")
  local cmd
  if config.is_wsl() then
    -- The Windows build is a zip, which GNU tar cannot read; Windows' own tar can, given Windows paths.
    local function win(p)
      return vim.trim(vim.fn.system({ "wslpath", "-w", p }))
    end
    cmd = { "/mnt/c/Windows/System32/tar.exe", "-xf", win(archive), "-C", win(folder) }
  elseif config.is_mac() and archive:match("%.zip$") then
    cmd = { "ditto", "-x", "-k", archive, folder }
  elseif config.is_windows() then
    -- Windows' own tar reads zips; a GNU tar earlier on PATH (Git's) does not.
    cmd = { (vim.env.SystemRoot or "C:/Windows") .. "/System32/tar.exe", "-xf", archive, "-C", folder }
  else
    cmd = { "tar", "-xf", archive, "-C", folder }
  end
  run(cmd, { text = true }, function(res)
    if res.code == 0 then
      cb(true)
    else
      cb(false, "could not unpack: " .. vim.trim(res.stderr or res.stdout or ""))
    end
  end)
end

local function fail(msg)
  log.warn("Install failed: %s", msg)
  notify("install failed: " .. msg, vim.log.levels.ERROR)
end

--- Removes a file or folder tree, ignoring what is not there.
local function remove(path)
  if vim.uv.fs_stat(path) then
    vim.fn.delete(path, "rf")
  end
end

--- A path compared as Windows compares paths: lower case, forward slashes, and from WSL a Windows path as WSL sees it.
function M.path_key(p)
  local key = p:gsub("\\", "/"):lower()
  if config.is_wsl() then
    key = key:gsub("^(%a):/", "/mnt/%1/")
  end
  return key
end

--- `cb(programs_or_nil)`: the programs of the Contrepoint apps running now, from Windows (and from WSL, the Windows
--- ones). Nil when they could not be listed. Elsewhere `{}`: removing a running app's files does not stop it there.
function M.running_programs(cb)
  if not (config.is_windows() or config.is_wsl()) then
    cb({})
    return
  end
  local ps = config.is_windows() and "powershell.exe" or "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe"
  run({ ps, "-NoProfile", "-NonInteractive", "-Command",
    -- none running is not a failure: Get-Process then sets the exit code, hence exit 0
    "Get-Process -Name Contrepoint.Godot,Contrepoint.Wpf -ErrorAction SilentlyContinue | ForEach-Object { $_.Path }; exit 0" },
    { text = true }, function(res)
      if res.code ~= 0 then
        cb(nil)
        return
      end
      local programs = {}
      for line in (res.stdout or ""):gmatch("[^\r\n]+") do
        if vim.trim(line) ~= "" then
          programs[#programs + 1] = vim.trim(line)
        end
      end
      cb(programs)
    end)
end

--- Removes the installed versions under <root>/app other than `keep`, except one holding a program in `running` (its
--- files are in use: on Windows only the open ones would refuse, and the rest of the app would go). Returns the
--- versions removed and those kept.
function M.remove_old_versions(root, keep, running)
  local removed, kept = {}, {}
  local busy = vim.tbl_map(M.path_key, running or {})
  for _, dir in ipairs(vim.fn.glob(root .. "/app/*", false, true)) do
    local version = vim.fs.basename(dir)
    if version ~= keep and vim.fn.isdirectory(dir) == 1 then
      local prefix = M.path_key(dir) .. "/"
      local in_use = vim.iter(busy):any(function(b)
        return b:sub(1, #prefix) == prefix
      end)
      if in_use or vim.fn.delete(dir, "rf") ~= 0 then
        kept[#kept + 1] = version
      else
        removed[#removed + 1] = version
      end
    end
  end
  return removed, kept
end

--- After an install: the older versions go, unless their app is running or the running apps cannot be listed.
local function clean_up(root, keep, done)
  M.running_programs(function(running)
    if not running then
      log.info("Older app versions kept: the running apps could not be listed")
      done()
      return
    end
    local removed, kept = M.remove_old_versions(root, keep, running)
    if #removed > 0 then
      log.info("Removed older app versions: %s", table.concat(removed, ", "))
    end
    if #kept > 0 then
      log.info("Kept older app versions (running or in use): %s; the next install tries again", table.concat(kept, ", "))
    end
    done()
  end)
end

--- Moves the unpacked `partial` folder to `target`, replacing what is there without losing it on a failure: the old
--- folder is renamed aside first (a rename onto an existing folder fails on Windows), put back when the new one cannot
--- take its place, and removed only once it has. Returns true, or nil and the error.
function M.move_into_place(partial, target)
  local aside
  if vim.uv.fs_stat(target) then
    local suffix = (vim.uv.random(4) or tostring(vim.uv.hrtime())):gsub(".", function(c)
      return string.format("%02x", c:byte())
    end)
    aside = target .. ".old" .. suffix
    local moved, merr = vim.uv.fs_rename(target, aside)
    if not moved then
      return nil, "could not move the installed copy aside: " .. tostring(merr)
    end
  end
  local renamed, rerr = vim.uv.fs_rename(partial, target)
  if not renamed then
    if aside then
      local back, berr = vim.uv.fs_rename(aside, target)
      if not back then
        log.warn("Could not put the installed copy back from %s: %s", aside, tostring(berr))
      end
    end
    return nil, rerr
  end
  if aside then
    remove(aside)
  end
  return true
end

--- Downloads, checks and unpacks `file` of `manifest` into its install folder under `root`; `done(program)` after.
function M.download_and_unpack(root, manifest, file, done)
  local base = M.base_url()
  local url = M.file_url(base, manifest.version, file.name)
  local target = M.install_folder(root, manifest.version, file)
  local downloads = root .. "/download"
  local archive = downloads .. "/" .. file.name
  local partial = target .. ".partial"
  vim.fn.mkdir(downloads, "p")
  remove(archive)
  remove(partial)
  if not M.is_allowed_url(url) then
    fail("refusing to download from " .. url .. ": only HTTPS, or HTTP to this machine")
    return
  end
  notify(string.format("downloading %s %s…", file.name, manifest.version))
  log.info("Downloading %s to %s", url, archive)
  -- An app build is about 100 MB; 1 GB is far above any.
  run(M.curl_args(url, 1024 * 1024 * 1024, { "-o", archive }), { text = true }, function(res)
    if res.code ~= 0 then
      remove(archive)
      fail("could not download " .. url .. ": " .. vim.trim(res.stderr or ""))
      return
    end
    M.sha256(archive, function(hex, err)
      if hex ~= file.sha256 then
        remove(archive)
        fail(err or string.format("%s does not match its checksum (expected SHA-256 %s, got %s); it was deleted",
          file.name, file.sha256, tostring(hex)))
        return
      end
      M.unpack(archive, partial, function(ok, uerr)
        remove(archive)
        local program = ok and M.find_program(partial, file.platform) or nil
        if not program then
          remove(partial)
          fail(uerr or (file.name .. " holds no Contrepoint program"))
          return
        end
        local renamed, rerr = M.move_into_place(partial, target)
        if not renamed then
          remove(partial)
          fail("could not move the app into place: " .. tostring(rerr))
          return
        end
        program = M.find_program(target, file.platform)
        if program and file.platform ~= "win-x64" then
          vim.uv.fs_chmod(program, 493) -- 0755: an archive may not keep the executable bit
        end
        log.info("Installed Contrepoint %s (%s) at %s", manifest.version, file.name, tostring(program))
        clean_up(root, manifest.version, function()
          done(program)
        end)
      end)
    end)
  end)
end

--- :Contrepoint install. `opts.yes` skips the question (tests).
function M.run(opts)
  opts = opts or {}
  local platform = M.platform()
  if not platform then
    notify("no Contrepoint app is built for this system", vim.log.levels.WARN)
    return
  end
  if vim.fn.executable("curl") ~= 1 then
    notify("curl is needed to download the app", vim.log.levels.ERROR)
    return
  end
  M.root(function(root, rerr)
    if not root then
      fail(rerr or "no folder to install into")
      return
    end
    local url = M.latest_manifest_url(M.base_url())
    if not M.is_allowed_url(url) then
      fail("refusing to read the release from " .. url .. ": only HTTPS, or HTTP to this machine (" .. M.BASE_URL_ENV .. ")")
      return
    end
    notify("looking for the newest release…")
    run(M.curl_args(url, 1024 * 1024), { text = true }, function(res)
      if res.code ~= 0 then
        fail("could not read " .. url .. ": " .. vim.trim(res.stderr or ""))
        return
      end
      local manifest, perr = M.parse_manifest(res.stdout)
      if not manifest then
        fail(perr)
        return
      end
      local file = M.select_file(manifest, platform, config.options.app_build)
      if not file then
        fail(string.format("the release %s has no app for %s", manifest.version, platform))
        return
      end
      local target = M.install_folder(root, manifest.version, file)
      local existing = M.find_program(target, file.platform)
      if existing then
        notify(string.format("Contrepoint %s is already installed (%s)", manifest.version, existing))
        if opts.done then
          opts.done(existing)
        end
        return
      end
      local function go()
        M.download_and_unpack(root, manifest, file, function(program)
          notify(string.format("installed Contrepoint %s; :Contrepoint connect starts it", manifest.version))
          if opts.done then
            opts.done(program)
          end
        end)
      end
      if opts.yes then
        go()
        return
      end
      local host = M.base_url():match("^%a+://([^/]+)") or M.base_url()
      local question = string.format("Download Contrepoint %s, %s, from %s? Its SHA-256 is checked before it is kept.",
        manifest.version, M.describe(file), host)
      vim.ui.select({ "Download and verify", "Cancel" }, { prompt = question }, function(choice)
        if choice == "Download and verify" then
          go()
        end
      end)
    end)
  end)
end

return M
