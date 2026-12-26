-- :Contrepoint install: downloads the app from the project's newest GitHub release, as the VS Code and Visual Studio
-- extensions do. It reads the release's contrepoint-manifest.json, picks the build for this system, asks before
-- downloading, checks the file's SHA-256 against the manifest and unpacks it under <shared>/app/<version>/<build>/, the
-- folder every editor shares (M.roots), where the launcher finds it. Only on the user's command: nothing downloads on
-- its own.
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

--- A version's numbers and pre-release (nil for none), or nil when `name` is not a version: major.minor.patch, then
--- possibly -<pre-release> and +<build>, and nothing else (a "1.0.3.bak" folder is not one).
function M.parse_version(name)
  if type(name) ~= "string" then
    return nil
  end
  local a, b, c, rest = name:match("^(%d+)%.(%d+)%.(%d+)(.*)$")
  if not a then
    return nil
  end
  local pre = rest:match("^%-([%w%.%-]+)")
  local after = pre and rest:sub(#pre + 2) or rest
  if after ~= "" and not after:match("^%+[%w%.%-]+$") then
    return nil
  end
  return { tonumber(a), tonumber(b), tonumber(c) }, pre
end

function M.is_version(name)
  return M.parse_version(name) ~= nil
end

--- Semantic version order: < 0, 0 or > 0 as `a` is older than, the same as or newer than `b`. A pre-release ranks
--- below its release; pre-releases compare part by part, numbers below words. Text that is not a version compares as
--- text.
function M.compare_versions(a, b)
  local x, xpre = M.parse_version(a)
  local y, ypre = M.parse_version(b)
  if not x or not y then
    return a == b and 0 or (tostring(a) < tostring(b) and -1 or 1)
  end
  for i = 1, 3 do
    if x[i] ~= y[i] then
      return x[i] < y[i] and -1 or 1
    end
  end
  if not xpre or not ypre then
    return (xpre and -1 or 0) + (ypre and 1 or 0)
  end
  local xs, ys = vim.split(xpre, ".", { plain = true }), vim.split(ypre, ".", { plain = true })
  for i = 1, math.min(#xs, #ys) do
    local xn, yn = xs[i]:match("^%d+$") and tonumber(xs[i]), ys[i]:match("^%d+$") and tonumber(ys[i])
    if xs[i] ~= ys[i] then
      if xn and yn then
        if xn ~= yn then
          return xn < yn and -1 or 1
        end
      elseif xn or yn then
        return xn and -1 or 1
      else
        return xs[i] < ys[i] and -1 or 1
      end
    end
  end
  return #xs == #ys and 0 or (#xs < #ys and -1 or 1)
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
  if not M.is_version(data.version) then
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
  return string.format("%s/app/%s/%s", root, version, M.build_name(file))
end

function M.build_name(file)
  return file.kind .. "-" .. file.platform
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

--- The folder every editor (Neovim, VS Code, Visual Studio) keeps the app in on macOS and Linux, the one the app's own
--- logs use: ~/Library/Application Support/Contrepoint, or $XDG_DATA_HOME/Contrepoint (~/.local/share/Contrepoint).
function M.unix_shared_root()
  local home = vim.uv.os_homedir()
  if config.is_mac() then
    return home .. "/Library/Application Support/Contrepoint"
  end
  local xdg = vim.env.XDG_DATA_HOME
  return ((xdg and xdg ~= "") and xdg or (home .. "/.local/share")) .. "/Contrepoint"
end

--- `cb(roots_or_nil, err)`: `roots.shared`, the folder every editor keeps the app in (%LOCALAPPDATA%\Contrepoint on
--- Windows and from WSL, the Windows one, where the Windows app has to be; else M.unix_shared_root()), and `roots.own`,
--- where this plugin put it up to 0.1.2 (%LOCALAPPDATA%\Contrepoint\Neovim, else stdpath("data")/contrepoint): still
--- read, and emptied into the shared folder.
function M.roots(cb)
  if config.is_windows() then
    local lad = vim.env.LOCALAPPDATA
    if lad and lad ~= "" then
      local shared = (lad:gsub("\\", "/"):gsub("/+$", "")) .. "/Contrepoint"
      cb({ shared = shared, own = shared .. "/Neovim" })
    else
      cb(nil, "%LOCALAPPDATA% is not set")
    end
  elseif config.is_wsl() then
    require("contrepoint.transport").resolve_local_app_data(function(lad, err)
      cb(lad and { shared = lad .. "/Contrepoint", own = lad .. "/Contrepoint/Neovim" } or nil, err)
    end)
  else
    cb({ shared = M.unix_shared_root(), own = vim.fn.stdpath("data") .. "/contrepoint" })
  end
end

--- The other editors' own folders of 1.0.2 and before (each holding an app/ folder), given M.roots' `roots`: Visual
--- Studio's %LOCALAPPDATA%\Contrepoint\VisualStudio on Windows and from WSL, and the VS Code extension's storage
--- (<Code's user folder>/User/globalStorage/drealform.contrepoint: %APPDATA%\Code, ~/Library/Application Support/Code,
--- $XDG_CONFIG_HOME/Code). Their old versions are cleaned up with the shared ones: those editors may never install again.
function M.other_roots(roots)
  local vscode = "/Code/User/globalStorage/drealform.contrepoint"
  if config.is_windows() or config.is_wsl() then
    local appdata = config.is_windows() and vim.env.APPDATA
    -- From WSL only %LOCALAPPDATA% is known: %APPDATA% is its Roaming sibling.
    appdata = (appdata and appdata ~= "") and (appdata:gsub("\\", "/"):gsub("/+$", ""))
      or (vim.fs.dirname(vim.fs.dirname(roots.shared)) .. "/Roaming")
    return { roots.shared .. "/VisualStudio", appdata .. vscode }
  end
  local home = vim.uv.os_homedir()
  if config.is_mac() then
    return { home .. "/Library/Application Support" .. vscode }
  end
  local xdg = vim.env.XDG_CONFIG_HOME
  return { ((xdg and xdg ~= "") and xdg or (home .. "/.config")) .. vscode }
end

--- On Windows and from WSL, the Windows user's %LOCALAPPDATA% as this Neovim sees it: the environment's on Windows,
--- the one transport.resolve_local_app_data found from WSL (nil until it ran). Nil when it is not known.
function M.local_app_data()
  local lad
  if config.is_windows() then
    lad = vim.env.LOCALAPPDATA
  elseif config.is_wsl() then
    lad = require("contrepoint.transport").local_app_data
  end
  return (lad and lad ~= "") and lad or nil
end

--- %LOCALAPPDATA%\Contrepoint as M.path_key gives it, or nil when %LOCALAPPDATA% is not known.
local function windows_shared_key()
  local lad = M.local_app_data()
  return lad and (M.path_key(lad):gsub("/+$", "") .. "/contrepoint") or nil
end

--- Whether `root` (a folder holding an app/ folder) is one the editors install into: the shared folder or an editor's
--- own folder of before (%LOCALAPPDATA%\Contrepoint or %LOCALAPPDATA%\Contrepoint\<editor>, none while %LOCALAPPDATA%
--- is not known; elsewhere M.unix_shared_root() or this plugin's stdpath("data")/contrepoint).
function M.is_app_root(root)
  root = root:gsub("\\", "/"):gsub("/+$", "")
  if config.is_windows() or config.is_wsl() then
    local base = windows_shared_key()
    if not base then
      return false
    end
    local key = M.path_key(root)
    if key == base then
      return true
    end
    local editor = key:sub(1, #base + 1) == base .. "/" and key:sub(#base + 2) or nil
    return editor ~= nil and editor ~= "" and not editor:find("/", 1, true)
  end
  return root == M.unix_shared_root() or root == vim.fn.stdpath("data") .. "/contrepoint"
end

--- The shared root that `root` (the folder holding an app/ folder) was replaced by, when it is this plugin's own folder
--- of 0.1.2 and before; nil for any other folder (the shared one, another editor's).
function M.shared_for_own(root)
  root = root:gsub("\\", "/"):gsub("/+$", "")
  if config.is_windows() or config.is_wsl() then
    local base = windows_shared_key()
    if base and M.path_key(root) == base .. "/neovim" then
      return root:sub(1, #root - #"/Neovim")
    end
    return nil
  end
  if root == vim.fn.stdpath("data") .. "/contrepoint" then
    return M.unix_shared_root()
  end
  return nil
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
    -- A failed wslpath prints its error, not a path: given to tar as one, it would fail with a misleading message.
    local function win(p)
      local out = vim.trim(vim.fn.system({ "wslpath", "-w", p }))
      if vim.v.shell_error ~= 0 or out == "" then
        return nil
      end
      return out
    end
    local win_archive, win_folder = win(archive), win(folder)
    if not win_archive or not win_folder then
      cb(false, "wslpath could not map " .. (win_archive and folder or archive) .. " to a Windows path")
      return
    end
    cmd = { "/mnt/c/Windows/System32/tar.exe", "-xf", win_archive, "-C", win_folder }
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

local function random_hex()
  return ((vim.uv.random(4) or tostring(vim.uv.hrtime())):gsub(".", function(c)
    return string.format("%02x", c:byte())
  end))
end

--- Whether a version folder holds an app: a build folder (<kind>-<platform>, no dot; not a partial unpack or leftover of
--- any editor) or, in the old flat layout, the program itself.
function M.has_app(version_dir)
  local handle = vim.uv.fs_scandir(version_dir)
  while handle do
    local name, kind = vim.uv.fs_scandir_next(handle)
    if not name then
      break
    end
    if kind == "directory" and not name:find(".", 1, true) or vim.tbl_contains(PROGRAMS, name) then
      return true
    end
  end
  return false
end

--- Whether a program in `folder` runs: one that cannot be opened for writing, which Windows refuses while it runs (and
--- Linux: ETXTBSY). Renaming the folder does not tell: Windows renames a running program's folder. Programs are the
--- .exe files, Linux .x86_64 ones and those of a macOS .app (Contents/MacOS); on macOS a running program can be opened,
--- so there only M.running_programs (Windows) or nothing sees one. A folder that cannot be listed, other than a missing
--- one, counts as running: what it holds is not known.
function M.has_running_program(folder)
  local function walk(dir, depth)
    local handle, _, code = vim.uv.fs_scandir(dir)
    if not handle then
      return code ~= "ENOENT"
    end
    while true do
      local name, kind = vim.uv.fs_scandir_next(handle)
      if not name then
        break
      end
      local full = dir .. "/" .. name
      if kind == "directory" then
        if depth > 0 and walk(full, depth - 1) then
          return true
        end
      elseif name:lower():match("%.exe$") or name:match("%.x86_64$") or vim.fs.basename(dir) == "MacOS" then
        local fd = vim.uv.fs_open(full, "r+", 0)
        if not fd then
          return true
        end
        vim.uv.fs_close(fd)
      end
    end
    return false
  end
  return walk(folder, 6)
end

--- Moves the build `build` of `version` from `own`/app into `shared`/app (both folders holding an app/ folder) when the
--- shared folder lacks it. `holds_program(folder)` says whether a build folder holds the program. Returns the build
--- folder to use: the shared one when its program is there, else the old one (kept where it is when its app runs, it
--- is on another drive or a shared folder without the program is in the way); nil when neither has the program.
function M.adopt(own, shared, version, build, holds_program)
  local from = string.format("%s/app/%s/%s", own, version, build)
  local to = string.format("%s/app/%s/%s", shared, version, build)
  local function holds(folder)
    return vim.uv.fs_stat(folder) ~= nil and holds_program(folder) and true or false
  end
  if holds(to) then
    return to
  end
  if not holds(from) then
    return nil
  end
  if vim.uv.fs_stat(to) then
    log.info("The app of Contrepoint %s stays in %s: %s is there without its program", version, from, to)
    return from
  end
  if M.has_running_program(from) then
    log.info("The app of Contrepoint %s stays in %s: it is running", version, from)
    return from
  end
  vim.fn.mkdir(vim.fs.dirname(to), "p")
  local moved, err = vim.uv.fs_rename(from, to)
  if not moved then
    if holds(to) then
      return to -- another editor moved it first
    end
    log.info("The app of Contrepoint %s stays in %s: it could not be moved to %s (%s)", version, from, to, tostring(err))
    return from
  end
  log.info("Moved the app of Contrepoint %s to the shared folder %s", version, to)
  if not M.has_app(vim.fs.dirname(from)) then
    remove(vim.fs.dirname(from))
  end
  return to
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
    "Get-Process -Name Contrepoint.Godot,Contrepoint.Wpf,Contrepoint.Terminal -ErrorAction SilentlyContinue | ForEach-Object { $_.Path }; exit 0" },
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

--- After an install of `keep`: removes the versions older than it under `roots`' app folders (the shared one and every
--- editor's own of before), but the newest older one holding an app, looked for across all of them. Newer versions stay:
--- a rollback keeps them for the next upgrade. A version holding a program in `running` stays (its files are in use: on
--- Windows only the open ones would refuse, and the rest of the app would go), and so does one M.has_running_program
--- sees. A version folder is renamed aside before it is deleted, so a deletion cut short leaves no half version.
--- Returns the versions removed and those kept (in use).
function M.remove_old_versions(roots, keep, running)
  local removed, kept = {}, {}
  local busy = vim.tbl_map(M.path_key, running or {})
  local dirs, previous = {}, nil
  for _, root in ipairs(type(roots) == "table" and roots or { roots }) do
    local app = root .. "/app"
    for _, dir in ipairs(vim.fn.glob(app .. "/.remove-*", true, true)) do
      remove(dir) -- left by a removal that could not finish
    end
    for _, dir in ipairs(vim.fn.glob(app .. "/*", true, true)) do
      local version = vim.fs.basename(dir)
      if M.is_version(version) and vim.fn.isdirectory(dir) == 1 and M.compare_versions(version, keep) < 0 then
        dirs[#dirs + 1] = dir
        if M.has_app(dir) and (not previous or M.compare_versions(version, previous) > 0) then
          previous = version
        end
      end
    end
  end
  for _, dir in ipairs(dirs) do
    local version = vim.fs.basename(dir)
    if version ~= previous then
      local prefix = M.path_key(dir) .. "/"
      local in_use = vim.iter(busy):any(function(b)
        return b:sub(1, #prefix) == prefix
      end)
      local aside = vim.fs.dirname(dir) .. "/.remove-" .. version .. "-" .. random_hex()
      if in_use or M.has_running_program(dir) or not vim.uv.fs_rename(dir, aside) then
        kept[#kept + 1] = version
      else
        remove(aside)
        if not vim.tbl_contains(removed, version) then
          removed[#removed + 1] = version
        end
      end
    end
  end
  return removed, kept
end

--- After an install: this version and the newest older one stay; older ones go, in the shared folder and every
--- editor's own old one, unless their app is running or the running apps cannot be listed.
local function clean_up(roots, keep, done)
  M.running_programs(function(running)
    if not running then
      log.info("Older app versions kept: the running apps could not be listed")
      done()
      return
    end
    local removed, kept = M.remove_old_versions(vim.list_extend({ roots.shared, roots.own }, M.other_roots(roots)), keep, running)
    if #removed > 0 then
      log.info("Removed older app versions: %s", table.concat(removed, ", "))
    end
    if #kept > 0 then
      log.info("Kept app versions in use: %s; the next install tries again", table.concat(kept, ", "))
    end
    done()
  end)
end

--- Moves the unpacked `partial` folder (a build for `platform`) to `target`. A target holding the program is kept and
--- `partial` removed: another editor installed the build first, and its app may be running. A target without the
--- program (removed by antivirus or by hand) is replaced without losing it on a failure: it is renamed aside first (a
--- rename onto an existing folder fails on Windows), put back when the new one cannot take its place, and removed only
--- once it has. When `partial` cannot take the place because another editor put its build there meanwhile, that build
--- is kept. Returns "moved" or "reused", or nil and the error.
function M.move_into_place(partial, target, platform)
  local function reuse()
    remove(partial)
    return "reused"
  end
  if M.find_program(target, platform) then
    return reuse()
  end
  local aside
  if vim.uv.fs_stat(target) then
    aside = target .. ".old" .. random_hex()
    local moved, merr = vim.uv.fs_rename(target, aside)
    if not moved then
      return nil, "could not move the installed copy aside: " .. tostring(merr)
    end
  end
  local renamed, rerr = vim.uv.fs_rename(partial, target)
  if not renamed then
    if M.find_program(target, platform) then
      if aside then
        remove(aside)
      end
      return reuse()
    end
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
  return "moved"
end

--- Downloads, checks and unpacks `file` of `manifest` into its install folder under `roots.shared`; `done(program)`
--- after. The download and the unpack go beside the build's folder under names of their own, so two editors installing
--- the same version at once do not meet.
function M.download_and_unpack(roots, manifest, file, done)
  local base = M.base_url()
  local url = M.file_url(base, manifest.version, file.name)
  local target = M.install_folder(roots.shared, manifest.version, file)
  local version_dir = vim.fs.dirname(target)
  local token = random_hex()
  local archive = version_dir .. "/.download-" .. token .. "-" .. file.name
  local partial = target .. ".partial-" .. token
  vim.fn.mkdir(version_dir, "p")
  local function failed(msg)
    -- A failed install leaves no empty folder.
    if not M.has_app(version_dir) then
      vim.uv.fs_rmdir(version_dir)
    end
    fail(msg)
  end
  if not M.is_allowed_url(url) then
    failed("refusing to download from " .. url .. ": only HTTPS, or HTTP to this machine")
    return
  end
  notify(string.format("downloading %s %s…", file.name, manifest.version))
  log.info("Downloading %s to %s", url, archive)
  -- An app build is about 100 MB; 1 GB is far above any.
  run(M.curl_args(url, 1024 * 1024 * 1024, { "-o", archive }), { text = true }, function(res)
    if res.code ~= 0 then
      remove(archive)
      failed("could not download " .. url .. ": " .. vim.trim(res.stderr or ""))
      return
    end
    M.sha256(archive, function(hex, err)
      if hex ~= file.sha256 then
        remove(archive)
        failed(err or string.format("%s does not match its checksum (expected SHA-256 %s, got %s); it was deleted",
          file.name, file.sha256, tostring(hex)))
        return
      end
      M.unpack(archive, partial, function(ok, uerr)
        remove(archive)
        local program = ok and M.find_program(partial, file.platform) or nil
        if not program then
          remove(partial)
          failed(uerr or (file.name .. " holds no Contrepoint program"))
          return
        end
        local placed, rerr = M.move_into_place(partial, target, file.platform)
        if not placed then
          remove(partial)
          failed("could not move the app into place: " .. tostring(rerr))
          return
        end
        program = M.find_program(target, file.platform)
        if program and file.platform ~= "win-x64" then
          vim.uv.fs_chmod(program, 493) -- 0755: an archive may not keep the executable bit
        end
        if placed == "reused" then
          log.info("Contrepoint %s was installed at %s by another editor meanwhile; using it", manifest.version, tostring(program))
        else
          log.info("Installed Contrepoint %s (%s) at %s", manifest.version, file.name, tostring(program))
        end
        clean_up(roots, manifest.version, function()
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
  M.roots(function(roots, rerr)
    if not roots then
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
      -- Already there, in the shared folder or (moved into it) in this plugin's own folder of 0.1.2 and before.
      local folder = M.adopt(roots.own, roots.shared, manifest.version, M.build_name(file), function(f)
        return M.find_program(f, file.platform) ~= nil
      end)
      local existing = folder and M.find_program(folder, file.platform)
      if existing then
        notify(string.format("Contrepoint %s is already installed (%s)", manifest.version, existing))
        if opts.done then
          opts.done(existing)
        end
        return
      end
      local function go()
        M.download_and_unpack(roots, manifest, file, function(program)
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
