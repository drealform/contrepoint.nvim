local install = require("contrepoint.install")
local launcher = require("contrepoint.launcher")
local config = require("contrepoint.config")

local SHA = string.rep("a", 64)

local function manifest_json(files, extra)
  local m = vim.tbl_extend("force", { schema = 1, version = "1.2.3", tag = "v1.2.3", repository = "drealform/contrepoint", files = files }, extra or {})
  return vim.json.encode(m)
end

local function file(kind, platform, name)
  return { name = name or (kind .. "-" .. platform .. ".zip"), kind = kind, platform = platform, size = 1000, sha256 = SHA, url = "https://example.com/x" }
end

local function touch(path)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  io.open(path, "w"):close()
end

--- The files and folders directly in `dir`, by name, sorted.
local function names(dir)
  local list = vim.tbl_map(vim.fs.basename, vim.fn.glob(dir .. "/*", true, true))
  table.sort(list)
  return list
end

--- Runs `fn` with the Windows user's %LOCALAPPDATA% known as `lad` (Windows: the environment; WSL: the path
--- transport resolved), then puts back what was there.
local function with_local_app_data(lad, fn)
  local transport = require("contrepoint.transport")
  local old_env, old_wsl = vim.env.LOCALAPPDATA, transport.local_app_data
  if config.is_windows() then
    vim.env.LOCALAPPDATA = lad
  else
    transport.local_app_data = lad
  end
  local ok, err = pcall(fn)
  vim.env.LOCALAPPDATA, transport.local_app_data = old_env, old_wsl
  if not ok then
    error(err, 0)
  end
end

T.test("install: a manifest is read only when it is one", function()
  local m = assert(install.parse_manifest("\239\187\191" .. manifest_json({ file("app-godot", "win-x64") })))
  T.eq("1.2.3", m.version)
  for _, case in ipairs({
    { "not json", "{" },
    { "schema", manifest_json({}, { schema = 2 }) },
    { "version", manifest_json({}, { version = "latest" }) },
    { "version suffix", manifest_json({}, { version = "1.0.3.bak" }) },
    { "files", vim.json.encode({ schema = 1, version = "1.2.3" }) },
    { "name", manifest_json({ file("app-godot", "win-x64", "../evil.zip") }) },
    { "sha", manifest_json({ vim.tbl_extend("force", file("app-godot", "win-x64"), { sha256 = "ABC" }) }) },
    { "size", manifest_json({ vim.tbl_extend("force", file("app-godot", "win-x64"), { size = 0 }) }) },
  }) do
    local ok, err = install.parse_manifest(case[2])
    T.eq(nil, ok, case[1])
    T.ok(type(err) == "string", case[1])
  end
end)

T.test("install: the Godot build by default, WPF only on Windows when asked, nothing for a missing platform", function()
  local m = assert(install.parse_manifest(manifest_json({
    file("app-godot", "win-x64"), file("app-wpf", "win-x64"), file("app-wpf-small", "win-x64"), file("app-godot", "linux-x64"),
  })))
  T.eq("app-godot", install.select_file(m, "win-x64", "godot").kind)
  T.eq("app-wpf", install.select_file(m, "win-x64", "wpf").kind)
  T.eq("app-godot", install.select_file(m, "linux-x64", "wpf").kind)
  T.eq(nil, install.select_file(m, "macos", "godot"))
end)

T.test("install: links come from the release address, never from the manifest", function()
  T.eq("https://github.com/drealform/contrepoint/releases/latest/download/contrepoint-manifest.json",
    install.latest_manifest_url("https://github.com/drealform/contrepoint/releases/download"))
  T.eq("https://h/releases/download/v1.2.3/a%20b.zip", install.file_url("https://h/releases/download", "1.2.3", "a b.zip"))
  T.ok(install.is_allowed_url("https://github.com/x"))
  T.ok(install.is_allowed_url("http://127.0.0.1:8000/x"))
  T.ok(not install.is_allowed_url("http://example.com/x"))
  T.ok(install.is_allowed_url("http://localhost/x"))
  T.ok(install.is_allowed_url("http://[::1]:8000/x"))
  -- A user part sends the request to the host after the @.
  T.ok(not install.is_allowed_url("http://localhost:8080@evil.com/x"))
  T.ok(not install.is_allowed_url("https://user@github.com/x"))
  T.ok(not install.is_allowed_url("https://github.com /x"))
  T.ok(not install.is_allowed_url("https://github.com\n/x"))
  T.ok(not install.is_allowed_url("ftp://github.com/x"))
  T.ok(not install.is_allowed_url("file:///etc/passwd"))
end)

T.test("install: curl keeps to the address's scheme, redirects included, with time and size limits", function()
  local args = install.curl_args("https://github.com/x", 100, { "-o", "out" })
  local line = table.concat(args, " ")
  T.ok(line:find("--proto =https --proto-redir =https", 1, true), line)
  T.ok(line:find("--connect-timeout 20", 1, true), line)
  T.ok(line:find("--speed-limit 1024 --speed-time 60", 1, true), line)
  T.ok(line:find("--max-filesize 100", 1, true), line)
  T.eq("https://github.com/x", args[#args])
  T.eq("out", args[#args - 1])
  T.ok(table.concat(install.curl_args("http://127.0.0.1:9/x", 1), " "):find("--proto =http,https", 1, true))
end)

T.test("install: the program is found inside the unpacked build, whatever folder the archive adds", function()
  local root = T.tmp .. "/find"
  touch(root .. "/win/Contrepoint-1.2.3/Contrepoint.Godot.exe")
  touch(root .. "/linux/Contrepoint.Godot.x86_64")
  touch(root .. "/mac/Contrepoint.app/Contents/MacOS/Contrepoint")
  T.ok(install.find_program(root .. "/win", "win-x64"):find("Contrepoint%-1.2.3/Contrepoint.Godot.exe$"))
  T.ok(install.find_program(root .. "/linux", "linux-x64"):find("Contrepoint.Godot.x86_64$"))
  T.ok(install.find_program(root .. "/mac", "macos"):find("Contrepoint.app/Contents/MacOS/Contrepoint$"))
  T.eq(nil, install.find_program(root .. "/win", "linux-x64"))
end)

T.test("launcher: finds the shared folder's and the editors' older downloads (<version>/<build>/) and the flat layout, newest first", function()
  local lad = T.tmp .. "/lad2"
  touch(lad .. "/Contrepoint/VisualStudio/app/1.0.9/app-wpf-win-x64/Contrepoint.Wpf.exe")
  touch(lad .. "/Contrepoint/Neovim/app/1.0.10/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(lad .. "/Contrepoint/default/app/1.0.2/Contrepoint.Godot.exe")
  touch(lad .. "/Contrepoint/app/1.0.10/app-godot-win-x64/Contrepoint.Godot.exe")
  local c = launcher.candidates(lad)
  T.eq(4, #c)
  T.ok(c[1]:find("Contrepoint/app/1.0.10/app-godot-win-x64/Contrepoint.Godot.exe", 1, true), c[1])
  T.ok(c[2]:find("Neovim/app/1.0.10/app-godot-win-x64/Contrepoint.Godot.exe", 1, true), c[2])
  T.ok(c[3]:find("1.0.9/app-wpf-win-x64/Contrepoint.Wpf.exe", 1, true), c[3])
  T.ok(c[4]:find("1.0.2/Contrepoint.Godot.exe", 1, true), c[4])
end)

T.test("launcher: an editor's leftovers (.partial-x, .old<hex>, a removal) are never started", function()
  local root = T.tmp .. "/leftovers/app"
  touch(root .. "/1.0.3/app-godot-win-x64.partial/Contrepoint.Godot.exe")
  touch(root .. "/1.0.3/app-godot-win-x64.partial-0a1b/Contrepoint.Godot.exe")
  touch(root .. "/1.0.3/.partial-0a1b/Contrepoint.Godot.exe")
  touch(root .. "/1.0.3/app-godot-win-x64.old0a1b2c3d/Contrepoint.Godot.exe")
  touch(root .. "/.remove-1.0.4-0a1b/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(root .. "/1.0.2/app-godot-win-x64/Contrepoint.Godot.exe")
  local c = launcher.programs_in({ root }, "win-x64")
  T.eq(1, #c, vim.inspect(c))
  T.ok(c[1]:find("1.0.2/app-godot-win-x64/Contrepoint.Godot.exe", 1, true), c[1])
end)

T.test("install: versions are major.minor.patch with a pre-release below its release", function()
  T.ok(install.is_version("1.0.3"))
  T.ok(install.is_version("1.0.3-rc.1"))
  T.ok(install.is_version("1.0.3-rc.1+build.5"))
  T.ok(install.is_version("1.0.3+build.5"))
  for _, name in ipairs({ "1.0.3.bak", "1.0", "1.0.3-", "1.0.3 copy", "v1.0.3", "1.0.3-rc.1.old0a1b+" }) do
    T.ok(not install.is_version(name), name)
  end
  local ordered = { "0.9.10", "1.0.0", "1.0.1-alpha", "1.0.1-alpha.1", "1.0.1-alpha.beta", "1.0.1-beta.2", "1.0.1-beta.11", "1.0.1-rc.1", "1.0.1", "1.0.10" }
  for i = 1, #ordered - 1 do
    T.eq(-1, install.compare_versions(ordered[i], ordered[i + 1]), ordered[i] .. " < " .. ordered[i + 1])
    T.eq(1, install.compare_versions(ordered[i + 1], ordered[i]), ordered[i + 1] .. " > " .. ordered[i])
  end
  T.eq(0, install.compare_versions("1.0.1+a", "1.0.1+b"))
end)

T.test("launcher: a release ranks above its pre-release, and a folder that is not a version is never started", function()
  local root = T.tmp .. "/prerelease/app"
  touch(root .. "/1.0.1-rc.1/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(root .. "/1.0.1/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(root .. "/1.0.3.bak/app-godot-win-x64/Contrepoint.Godot.exe")
  local c = launcher.programs_in({ root }, "win-x64")
  T.eq(2, #c, vim.inspect(c))
  T.ok(c[1]:find("/1.0.1/", 1, true), c[1])
  T.ok(c[2]:find("/1.0.1-rc.1/", 1, true), c[2])

  local removed = install.remove_old_versions(vim.fs.dirname(root), "9.9.9", {})
  T.ok(not vim.tbl_contains(removed, "1.0.3.bak"), vim.inspect(removed))
  T.ok(vim.uv.fs_stat(root .. "/1.0.3.bak"), "a folder that is not a version is left alone")
end)

T.test("install: only %LOCALAPPDATA%\\Contrepoint and its editor folders are app roots on Windows and from WSL", function()
  if not (config.is_windows() or config.is_wsl()) then
    print("skip   Windows app roots: Windows and WSL only")
    return
  end
  local lad = config.is_windows() and "C:\\Users\\u\\AppData\\Local" or "/mnt/c/Users/u/AppData/Local"
  local unix = (lad:gsub("\\", "/"))
  with_local_app_data(lad, function()
    T.ok(install.is_app_root(unix .. "/Contrepoint"))
    T.ok(install.is_app_root(unix:upper() .. "/CONTREPOINT/VisualStudio/"))
    T.ok(install.is_app_root(lad .. "\\Contrepoint\\Neovim"))
    T.ok(not install.is_app_root(unix .. "/Contrepoint/VisualStudio/more"))
    T.ok(not install.is_app_root(unix .. "/Other/Contrepoint"))
    T.ok(not install.is_app_root("/home/u/builds/Contrepoint"))
    T.ok(not install.is_app_root("/home/u/builds/contrepoint/neovim"))
    T.eq(nil, install.shared_for_own("/home/u/builds/Contrepoint/Neovim"))
    T.eq(unix .. "/Contrepoint", install.shared_for_own(unix .. "/Contrepoint/Neovim"))
  end)
  with_local_app_data(nil, function()
    T.ok(not install.is_app_root(unix .. "/Contrepoint"), "no root while %LOCALAPPDATA% is not known")
    T.eq(nil, install.shared_for_own(unix .. "/Contrepoint/Neovim"))
  end)
end)

T.test("install: the app goes to the folder every editor shares; the plugin's own old folder is only read", function()
  if config.is_windows() then
    with_local_app_data("C:\\Users\\u\\AppData\\Local", function()
      local roots
      install.roots(function(r)
        roots = r
      end)
      T.eq({ shared = "C:/Users/u/AppData/Local/Contrepoint", own = "C:/Users/u/AppData/Local/Contrepoint/Neovim" }, roots)
      T.eq("C:/Users/u/AppData/Local/Contrepoint", install.shared_for_own("C:\\Users\\u\\AppData\\Local\\Contrepoint\\Neovim"))
      T.eq(nil, install.shared_for_own("C:/Users/u/AppData/Local/Contrepoint/VisualStudio"))
      T.eq(nil, install.shared_for_own("C:/Users/u/AppData/Local/Contrepoint"))
    end)
    with_local_app_data("", function()
      local roots, err
      install.roots(function(r, e)
        roots, err = r, e
      end)
      T.eq(nil, roots)
      T.ok(err, "an empty %LOCALAPPDATA% is not a folder")
    end)
  elseif not config.is_wsl() then
    local old = vim.env.XDG_DATA_HOME
    vim.env.XDG_DATA_HOME = "/data"
    local expected = config.is_mac() and (vim.uv.os_homedir() .. "/Library/Application Support/Contrepoint") or "/data/Contrepoint"
    T.eq(expected, install.unix_shared_root())
    vim.env.XDG_DATA_HOME = old
    T.eq(install.unix_shared_root(), install.shared_for_own(vim.fn.stdpath("data") .. "/contrepoint"))
  end
end)

T.test("launcher: the terminal program is found beside the app, on macOS beside the .app", function()
  local root = vim.fs.normalize(vim.fn.tempname())
  touch(root .. "/win/Contrepoint.Godot.exe")
  T.eq(nil, launcher.terminal_beside(root .. "/win/Contrepoint.Godot.exe"))
  touch(root .. "/win/Contrepoint.Terminal.exe")
  T.eq(root .. "/win/Contrepoint.Terminal.exe", launcher.terminal_beside(root .. "/win/Contrepoint.Godot.exe"))
  touch(root .. "/mac/Contrepoint.app/Contents/MacOS/Contrepoint")
  touch(root .. "/mac/Contrepoint.Terminal")
  T.eq(root .. "/mac/Contrepoint.Terminal", launcher.terminal_beside(root .. "/mac/Contrepoint.app/Contents/MacOS/Contrepoint"))
end)

T.test("launcher: app_build terminal runs the program in a split, shows it again, and leaves no window behind", function()
  config.setup({ app_build = "terminal" })
  -- Any program that waits for input stands in for the terminal: this Neovim itself.
  local code = vim.api.nvim_get_current_win()
  local beside = launcher.terminal_beside
  launcher.terminal_beside = function() return vim.v.progpath end
  local started = launcher.start(vim.v.progpath)
  launcher.terminal_beside = beside
  T.ok(started)
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  T.ok(win ~= code)
  T.eq("terminal", vim.bo[buf].buftype)
  vim.api.nvim_win_close(win, true)
  T.ok(launcher.show_terminal())
  T.eq(buf, vim.api.nvim_win_get_buf(0))
  vim.fn.jobstop(vim.bo[buf].channel)
  T.ok(vim.wait(30000, function() return not vim.api.nvim_buf_is_valid(buf) end))
  T.eq(false, launcher.show_terminal())
  config.setup({})
end)

T.test("launcher: starting a build from the plugin's own old folder moves it into the shared one", function()
  if not config.is_windows() then
    print("skip   adopting an old install: native Windows paths")
    return
  end
  local lad = T.tmp .. "/adopt"
  with_local_app_data(lad, function()
    local own = lad .. "/Contrepoint/Neovim/app/1.0.2/app-godot-win-x64/Contrepoint/Contrepoint.Godot.exe"
    touch(own)
    local moved = launcher.prepare(own)
    T.eq(lad .. "/Contrepoint/app/1.0.2/app-godot-win-x64/Contrepoint/Contrepoint.Godot.exe", moved)
    T.ok(vim.uv.fs_stat(moved), "the program is in the shared folder")
    T.eq({ "app-godot-win-x64" }, names(lad .. "/Contrepoint/app/1.0.2"), "no marker is written")
    T.eq(nil, vim.uv.fs_stat(lad .. "/Contrepoint/Neovim/app/1.0.2"), "the emptied old version folder is gone")
    T.eq(moved, launcher.prepare(moved))

    -- Another editor's old download is started where it is.
    local vs = lad .. "/Contrepoint/VisualStudio/app/1.0.1/app-wpf-win-x64/Contrepoint.Wpf.exe"
    touch(vs)
    T.eq(vs, launcher.prepare(vs))

    -- A build whose app runs (a running copy of PING.EXE) is started where it is, and moved once it has stopped.
    local busy = lad .. "/Contrepoint/Neovim/app/1.0.3/app-godot-win-x64/Contrepoint.Godot.exe"
    vim.fn.mkdir(vim.fs.dirname(busy), "p")
    vim.uv.fs_copyfile((vim.env.SystemRoot or "C:/Windows") .. "/System32/PING.EXE", busy)
    local proc = vim.system({ busy, "-n", "30", "127.0.0.1" }, { cwd = T.tmp })
    T.wait(function()
      return install.has_running_program(vim.fs.dirname(busy))
    end, nil, "the copy runs")
    local ok, kept = pcall(launcher.prepare, busy)
    local running = install.has_running_program(vim.fs.dirname(busy))
    proc:kill(9)
    proc:wait(5000)
    T.ok(ok, kept)
    T.ok(running, "the running copy is seen")
    T.eq(busy, kept)
    T.eq(lad .. "/Contrepoint/app/1.0.3/app-godot-win-x64/Contrepoint.Godot.exe", launcher.prepare(busy))

    -- A program of the user's own, outside the editors' app folders, is left alone.
    T.eq(lad .. "/mine/Contrepoint.Godot.exe", launcher.prepare(lad .. "/mine/Contrepoint.Godot.exe"))
    local mine = lad .. "/mine/builds/app/1.0.0/b/Contrepoint.Godot.exe"
    touch(mine)
    T.eq(mine, launcher.prepare(mine))

    -- A Contrepoint folder elsewhere is not an editor's: left alone.
    local other = lad .. "/elsewhere/Contrepoint/Neovim/app/1.0.2/app-godot-win-x64/Contrepoint.Godot.exe"
    touch(other)
    T.eq(other, launcher.prepare(other))
    T.ok(vim.uv.fs_stat(other))
  end)
end)

T.test("launcher: an old build goes to the shared folder only when the shared one holds no folder for it, and starts there only when its program is there", function()
  if not (config.is_windows() or config.is_wsl()) then
    print("skip   adopting into the shared folder: Windows and WSL only")
    return
  end
  local lad = T.tmp .. "/adopt-partial"
  with_local_app_data(lad, function()
    -- The shared build folder is there without its program: the old copy is started where it is.
    local own = lad .. "/Contrepoint/Neovim/app/1.0.4/app-godot-win-x64/Contrepoint.Godot.exe"
    touch(own)
    touch(lad .. "/Contrepoint/app/1.0.4/app-godot-win-x64/readme.txt")
    T.eq(own, launcher.prepare(own))
    T.ok(vim.uv.fs_stat(own), "the old copy stays")

    -- The shared build holds the program: it is started from there.
    local own5 = lad .. "/Contrepoint/Neovim/app/1.0.5/app-godot-win-x64/Contrepoint.Godot.exe"
    local shared5 = lad .. "/Contrepoint/app/1.0.5/app-godot-win-x64/Contrepoint.Godot.exe"
    touch(own5)
    touch(shared5)
    T.eq(shared5, launcher.prepare(own5))

    -- install: adopt answers the same way.
    local holds = function(folder)
      return install.find_program(folder, "win-x64") ~= nil
    end
    T.eq(lad .. "/Contrepoint/Neovim/app/1.0.4/app-godot-win-x64",
      install.adopt(lad .. "/Contrepoint/Neovim", lad .. "/Contrepoint", "1.0.4", "app-godot-win-x64", holds))
    T.eq(nil, install.adopt(lad .. "/Contrepoint/Neovim", lad .. "/Contrepoint", "1.0.6", "app-godot-win-x64", holds))
  end)
end)

T.test("install: a folder that cannot be listed counts as running; a missing one does not", function()
  local dir = T.tmp .. "/unlistable/app/1.0.0"
  touch(dir .. "/app-godot-win-x64/readme.txt")
  T.eq(false, install.has_running_program(T.tmp .. "/unlistable/missing"))
  T.eq(false, install.has_running_program(dir))
  local real = vim.uv.fs_scandir
  vim.uv.fs_scandir = function(path)
    if path:find("app-godot-win-x64", 1, true) then
      return nil, "EACCES: permission denied: " .. path, "EACCES"
    end
    return real(path)
  end
  local ok, running = pcall(install.has_running_program, dir)
  vim.uv.fs_scandir = real
  T.ok(ok, running)
  T.eq(true, running)
end)

-- A whole install against a fake release on this machine: needs Python for the server and only runs where the build
-- is a zip that Windows' tar packs (native Windows).
local python = vim.fn.executable("python") == 1 and "python" or (vim.fn.executable("python3") == 1 and "python3" or nil)

--- Serves a fake release of 9.8.7 with one Godot build (its manifest SHA-256 replaced by `sha` when given), runs the
--- install into `lad` (with %APPDATA% at `lad`/Roaming: the clean-up must never reach the user's VS Code storage), and
--- returns the program installed (nil when it failed) and the archive's name.
local function install_from_fake_release(name, lad, sha)
  local base = T.tmp .. "/" .. name
  local site = base .. "/site"
  touch(base .. "/build/Contrepoint/Contrepoint.Godot.exe")
  local zip_name = "contrepoint-godot-win-x64-9.8.7.zip"
  local zip = base .. "/" .. zip_name
  local tar = (vim.env.SystemRoot or "C:/Windows") .. "/System32/tar.exe"
  T.eq(0, vim.system({ tar, "-a", "-cf", zip, "-C", base .. "/build", "Contrepoint" }):wait().code, "zip built")
  local hash
  install.sha256(zip, function(h)
    hash = h or "none"
  end)
  T.wait(function()
    return hash ~= nil
  end, nil, "hash")
  local files = { { name = zip_name, kind = "app-godot", platform = "win-x64", size = vim.uv.fs_stat(zip).size, sha256 = sha or hash, url = "http://127.0.0.1/x" } }
  vim.fn.mkdir(site .. "/releases/latest/download", "p")
  vim.fn.mkdir(site .. "/releases/download/v9.8.7", "p")
  vim.fn.writefile({ vim.json.encode({ schema = 1, version = "9.8.7", files = files }) }, site .. "/releases/latest/download/contrepoint-manifest.json")
  vim.uv.fs_copyfile(zip, site .. "/releases/download/v9.8.7/" .. zip_name)

  -- Port 0: the system gives a free one, and the server's first line names it once it listens.
  local said, port = "", nil
  local server = vim.system({ python, "-u", "-m", "http.server", "0", "--bind", "127.0.0.1", "--directory", site }, {
    stdout = function(_, data)
      said = said .. (data or "")
      port = port or said:match("port (%d+)")
    end,
  })
  T.wait(function()
    return port ~= nil
  end, nil, "the local server listens")
  local old_env, old_lad, old_appdata = vim.env.WB_RELEASE_BASE_URL, vim.env.LOCALAPPDATA, vim.env.APPDATA
  vim.env.WB_RELEASE_BASE_URL = "http://127.0.0.1:" .. port .. "/releases/download"
  vim.env.LOCALAPPDATA = lad
  vim.env.APPDATA = lad .. "/Roaming"
  -- The cleanup after an install also reaches the other editors' folders, which other_roots finds from the user's own
  -- (%APPDATA%, the home folder on Linux and macOS): the test keeps them inside its own folder on every system. (An
  -- earlier run with only %LOCALAPPDATA% redirected emptied the real VS Code storage's app folder.)
  local real_other_roots = install.other_roots
  install.other_roots = function(roots)
    return { roots.shared .. "/VisualStudio", lad .. "/Roaming/Code/User/globalStorage/drealform.contrepoint" }
  end
  config.setup({ app_build = "godot" })
  local program
  install.run({ yes = true, done = function(p)
    program = p
  end })
  -- a failed install calls nothing back: wait for the log line either way ends with
  local log = require("contrepoint.log")
  local first = #log.lines
  vim.wait(20000, function()
    if program then
      return true
    end
    for i = first + 1, #log.lines do
      if log.lines[i]:find("Install failed", 1, true) then
        return true
      end
    end
    return false
  end, 100)
  server:kill(15)
  vim.env.WB_RELEASE_BASE_URL, vim.env.LOCALAPPDATA, vim.env.APPDATA = old_env, old_lad, old_appdata
  install.other_roots = real_other_roots
  config.setup({})
  return program, zip_name
end

local function windows_with_python()
  if not python or not config.is_windows() then
    print("skip   install end to end: needs native Windows and Python")
    return false
  end
  return true
end

T.test("install: downloads, checks and unpacks the release's build, then the launcher finds it", function()
  if not windows_with_python() then
    return
  end
  local lad = T.tmp .. "/lad3"
  touch(lad .. "/Contrepoint/Neovim/app/9.0.0/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(lad .. "/Contrepoint/VisualStudio/app/9.0.5/app-wpf-win-x64/Contrepoint.Wpf.exe")
  local code = lad .. "/Roaming/Code/User/globalStorage/drealform.contrepoint/app"
  touch(code .. "/9.0.7/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(lad .. "/Contrepoint/app/9.1.0/app-godot-win-x64/Contrepoint.Godot.exe")
  local program = install_from_fake_release("rel-ok", lad)
  T.ok(program and program:find("Contrepoint/app/9.8.7/app-godot-win-x64/", 1, true), tostring(program))
  T.eq(program, launcher.candidates(lad)[1])
  T.eq({ "app-godot-win-x64" }, names(lad .. "/Contrepoint/app/9.8.7"), "the download and the unpack are removed; no marker is written")
  T.eq(nil, vim.uv.fs_stat(lad .. "/Contrepoint/Neovim/app/9.0.0"), "an older version is removed")
  T.eq(nil, vim.uv.fs_stat(lad .. "/Contrepoint/VisualStudio/app/9.0.5"), "another editor's too")
  T.eq(nil, vim.uv.fs_stat(code .. "/9.0.7"), "and the VS Code extension's")
  T.ok(vim.uv.fs_stat(lad .. "/Contrepoint/app/9.1.0"), "the newest older one is kept")
end)

T.test("install: a file that does not match its SHA-256 is deleted and nothing is installed", function()
  if not windows_with_python() then
    return
  end
  local lad = T.tmp .. "/lad4"
  local log = require("contrepoint.log")
  local first = #log.lines
  local program = install_from_fake_release("rel-bad", lad, string.rep("0", 64))
  T.eq(nil, program)
  local said = table.concat(vim.list_slice(log.lines, first + 1), "\n")
  T.ok(said:find("does not match its checksum", 1, true), "the reason is the checksum: " .. said)
  T.eq(nil, vim.uv.fs_stat(lad .. "/Contrepoint/app/9.8.7"), "nothing unpacked, the download deleted")
  T.eq(0, #launcher.candidates(lad))
end)

T.test("install: after an install this version and the newest older one stay, across the shared and every old folder", function()
  local shared = T.tmp .. "/clean"
  local own, vs, code = shared .. "/Neovim", shared .. "/VisualStudio", T.tmp .. "/clean-code"
  local function with_app(root, version)
    touch(root .. "/app/" .. version .. "/app-godot-win-x64/Contrepoint.Godot.exe")
  end
  with_app(vs, "1.0.1")
  with_app(code, "1.0.1")
  with_app(own, "1.0.2")
  with_app(code, "1.0.3")
  with_app(shared, "1.0.4")
  with_app(shared, "2.0.0") -- newer: kept for the next upgrade
  with_app(shared, "1.0.0.bak") -- not a version: left alone
  touch(shared .. "/app/.remove-0.8.0-0a1b/x.txt") -- an unfinished removal
  local removed, kept = install.remove_old_versions({ shared, own, vs, code }, "1.0.4", {})
  table.sort(removed)
  T.eq({ "1.0.1", "1.0.2" }, removed)
  T.eq({}, kept)
  T.eq({ "1.0.0.bak", "1.0.4", "2.0.0" }, names(shared .. "/app"))
  T.eq({ "1.0.3" }, names(code .. "/app"))
  T.eq({}, names(own .. "/app"))
  T.eq({}, names(vs .. "/app"))
  T.eq({ "app-godot-win-x64" }, names(code .. "/app/1.0.3"), "no marker is written")
  T.eq(nil, vim.uv.fs_stat(shared .. "/app/.remove-0.8.0-0a1b"), "an unfinished removal is finished")
end)

T.test("install: versions compare as numbers, and an older folder without an app is not the one kept", function()
  local root = T.tmp .. "/clean-numbers"
  for _, v in ipairs({ "1.0.2", "1.0.9", "1.0.10" }) do
    touch(root .. "/app/" .. v .. "/app-godot-win-x64/Contrepoint.Godot.exe")
  end
  vim.fn.mkdir(root .. "/app/1.0.10-rc.1", "p") -- left empty by a failed download
  local removed = install.remove_old_versions({ root }, "1.0.10", {})
  table.sort(removed)
  T.eq({ "1.0.10-rc.1", "1.0.2" }, removed)
  T.eq({ "1.0.10", "1.0.9" }, names(root .. "/app"))
end)

T.test("install: a version whose app is running stays, as Windows lists it", function()
  local root = T.tmp .. "/clean-running"
  for _, v in ipairs({ "1.0.1", "1.0.2", "1.0.3" }) do
    touch(root .. "/app/" .. v .. "/app-godot-win-x64/Contrepoint.Godot.exe")
  end
  -- as Windows lists it: backslashes, another case
  local running = { ((root .. "/APP/1.0.2/app-godot-win-x64/Contrepoint.Godot.exe"):gsub("/", "\\")) }
  local removed, kept = install.remove_old_versions({ root }, "1.0.4", running)
  T.eq({ "1.0.1" }, removed)
  T.eq({ "1.0.2" }, kept)
  T.eq({ "1.0.2", "1.0.3" }, names(root .. "/app"))
end)

T.test("install: the other editors' old folders are Visual Studio's and the VS Code extension's storage", function()
  if config.is_windows() then
    local old = vim.env.APPDATA
    vim.env.APPDATA = "C:\\Users\\u\\AppData\\Roaming"
    T.eq({ "C:/L/Contrepoint/VisualStudio", "C:/Users/u/AppData/Roaming/Code/User/globalStorage/drealform.contrepoint" },
      install.other_roots({ shared = "C:/L/Contrepoint" }))
    vim.env.APPDATA = old
  elseif config.is_wsl() then
    T.eq({ "/mnt/c/Users/u/AppData/Local/Contrepoint/VisualStudio", "/mnt/c/Users/u/AppData/Roaming/Code/User/globalStorage/drealform.contrepoint" },
      install.other_roots({ shared = "/mnt/c/Users/u/AppData/Local/Contrepoint" }))
  elseif config.is_mac() then
    T.eq({ vim.uv.os_homedir() .. "/Library/Application Support/Code/User/globalStorage/drealform.contrepoint" }, install.other_roots({ shared = "/s" }))
  else
    local old = vim.env.XDG_CONFIG_HOME
    vim.env.XDG_CONFIG_HOME = "/config"
    T.eq({ "/config/Code/User/globalStorage/drealform.contrepoint" }, install.other_roots({ shared = "/s" }))
    vim.env.XDG_CONFIG_HOME = old
  end
end)

T.test("install: a running app is listed from Windows with its program", function()
  if not config.is_windows() then
    print("skip   running apps: native Windows only")
    return
  end
  local dir = T.tmp .. "/run/app/1.0.0/app-godot-win-x64"
  vim.fn.mkdir(dir, "p")
  touch(T.tmp .. "/run/app/1.5.0/app-godot-win-x64/Contrepoint.Godot.exe") -- the older version kept
  local program = dir .. "/Contrepoint.Godot.exe"
  vim.uv.fs_copyfile((vim.env.SystemRoot or "C:/Windows") .. "/System32/PING.EXE", program)
  local proc = vim.system({ program, "-n", "15", "127.0.0.1" })
  T.wait(function()
    return install.has_running_program(dir)
  end, nil, "the copy runs")
  local listed
  install.running_programs(function(p)
    listed = p or false
  end)
  T.wait(function()
    return listed ~= nil
  end, 15000, "listed")
  local removed, kept = install.remove_old_versions(T.tmp .. "/run", "2.0.0", listed or {})
  -- Without the list too: its program cannot be opened for writing while it runs.
  local removed2, kept2 = install.remove_old_versions(T.tmp .. "/run", "2.0.0", {})
  proc:kill(9)
  proc:wait(5000)
  T.eq({}, removed2)
  T.eq({ "1.0.0" }, kept2)
  T.eq({ "1.0.0" }, (install.remove_old_versions(T.tmp .. "/run", "2.0.0", {})), "removed once it has stopped")
  T.ok(listed, "the running apps could be listed")
  T.ok(vim.iter(listed):any(function(p)
    return install.path_key(p) == install.path_key(program)
  end), "the copy is listed: " .. vim.inspect(listed))
  T.eq({}, removed)
  T.eq({ "1.0.0" }, kept)
end)

T.test("hello: another editor protocol is shown, saying which side to update", function()
  local host = require("contrepoint.host")
  T.eq(nil, host.protocol_mismatch(host.PROTOCOL_VERSION, "1.0.0"))
  T.eq(nil, host.protocol_mismatch(nil, nil))
  T.ok(host.protocol_mismatch(host.PROTOCOL_VERSION + 1, "2.0.0"):find("update the plugin", 1, true))
  T.ok(host.protocol_mismatch(host.PROTOCOL_VERSION - 1, "0.9.0"):find(":Contrepoint install", 1, true))
end)

T.test("install: a new build replaces the installed one of its version, leaving nothing aside", function()
  local root = T.tmp .. "/swap-ok/app/1.2.3"
  local target = root .. "/app-godot-win-x64"
  touch(target .. "/old.txt")
  touch(target .. ".partial/new.txt")
  local ok, err = install.move_into_place(target .. ".partial", target, "win-x64")
  T.eq("moved", ok, tostring(err))
  T.ok(vim.uv.fs_stat(target .. "/new.txt"), "the new build is in place")
  T.eq(nil, vim.uv.fs_stat(target .. "/old.txt"), "the old build is gone")
  T.eq({ "app-godot-win-x64" }, vim.tbl_map(vim.fs.basename, vim.fn.glob(root .. "/*", false, true)),
    "no .partial or .old folder is left")
end)

T.test("install: when the new build cannot take its place, the installed one stays", function()
  local root = T.tmp .. "/swap-fail/app/1.2.3"
  local target = root .. "/app-godot-win-x64"
  local partial = target .. ".partial"
  touch(target .. "/old.txt")
  touch(partial .. "/new.txt")
  local real = vim.uv.fs_rename
  vim.uv.fs_rename = function(from, to)
    if from == partial then
      return nil, "EPERM: operation not permitted"
    end
    return real(from, to)
  end
  local ok, res, err = pcall(install.move_into_place, partial, target, "win-x64")
  vim.uv.fs_rename = real
  T.ok(ok, res)
  T.eq(nil, res)
  T.ok(tostring(err):find("EPERM", 1, true), tostring(err))
  T.ok(vim.uv.fs_stat(target .. "/old.txt"), "the installed build is back in place")
  T.ok(vim.uv.fs_stat(partial .. "/new.txt"), "the new build is still where it was unpacked")
  local left = vim.tbl_map(vim.fs.basename, vim.fn.glob(root .. "/*", false, true))
  table.sort(left)
  T.eq({ "app-godot-win-x64", "app-godot-win-x64.partial" }, left, "nothing left aside")
end)

T.test("install: an installed build holding its program stays, and the new one is dropped", function()
  local root = T.tmp .. "/swap-keep/app/1.2.3"
  local target = root .. "/app-godot-win-x64"
  touch(target .. "/Contrepoint/Contrepoint.Godot.exe")
  touch(target .. ".partial/Contrepoint/Contrepoint.Godot.exe")
  touch(target .. ".partial/new.txt")
  local real = vim.uv.fs_rename
  local renamed = {}
  vim.uv.fs_rename = function(from, to)
    renamed[#renamed + 1] = from
    return real(from, to)
  end
  local ok, res, err = pcall(install.move_into_place, target .. ".partial", target, "win-x64")
  vim.uv.fs_rename = real
  T.ok(ok, res)
  T.eq("reused", res, tostring(err))
  T.eq({}, renamed, "the installed build is never renamed: its app may be running")
  T.ok(vim.uv.fs_stat(target .. "/Contrepoint/Contrepoint.Godot.exe"), "the installed build stays")
  T.eq(nil, vim.uv.fs_stat(target .. "/new.txt"))
  T.eq({ "app-godot-win-x64" }, vim.tbl_map(vim.fs.basename, vim.fn.glob(root .. "/*", true, true)), "the new build is removed")
end)

T.test("install: when another editor puts its build in place meanwhile, that build is used", function()
  local root = T.tmp .. "/swap-race/app/1.2.3"
  local target = root .. "/app-godot-win-x64"
  local partial = target .. ".partial"
  touch(partial .. "/Contrepoint.Godot.exe")
  touch(partial .. "/new.txt")
  local real = vim.uv.fs_rename
  vim.uv.fs_rename = function(from, to)
    if from == partial then
      touch(target .. "/Contrepoint.Godot.exe") -- the other editor, just before
      return nil, "EEXIST: file already exists"
    end
    return real(from, to)
  end
  local ok, res, err = pcall(install.move_into_place, partial, target, "win-x64")
  vim.uv.fs_rename = real
  T.ok(ok, res)
  T.eq("reused", res, tostring(err))
  T.ok(vim.uv.fs_stat(target .. "/Contrepoint.Godot.exe"))
  T.eq(nil, vim.uv.fs_stat(target .. "/new.txt"))
  T.eq({ "app-godot-win-x64" }, vim.tbl_map(vim.fs.basename, vim.fn.glob(root .. "/*", true, true)), "nothing left aside")
end)

T.test("install: a first install moves the build into place", function()
  local target = T.tmp .. "/swap-new/app/1.2.3/app-godot-win-x64"
  touch(target .. ".partial/new.txt")
  T.eq("moved", (install.move_into_place(target .. ".partial", target, "win-x64")))
  T.ok(vim.uv.fs_stat(target .. "/new.txt"))
  T.eq(nil, vim.uv.fs_stat(target .. ".partial"))
end)
