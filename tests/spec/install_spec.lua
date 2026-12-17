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

T.test("install: a manifest is read only when it is one", function()
  local m = assert(install.parse_manifest("\239\187\191" .. manifest_json({ file("app-godot", "win-x64") })))
  T.eq("1.2.3", m.version)
  for _, case in ipairs({
    { "not json", "{" },
    { "schema", manifest_json({}, { schema = 2 }) },
    { "version", manifest_json({}, { version = "latest" }) },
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

T.test("launcher: finds the editors' downloads (<version>/<build>/) and the old flat layout, newest first", function()
  local lad = T.tmp .. "/lad2"
  touch(lad .. "/Contrepoint/VisualStudio/app/1.0.9/app-wpf-win-x64/Contrepoint.Wpf.exe")
  touch(lad .. "/Contrepoint/Neovim/app/1.0.10/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(lad .. "/Contrepoint/default/app/1.0.2/Contrepoint.Godot.exe")
  local c = launcher.candidates(lad)
  T.eq(3, #c)
  T.ok(c[1]:find("1.0.10/app-godot-win-x64/Contrepoint.Godot.exe", 1, true), c[1])
  T.ok(c[2]:find("1.0.9/app-wpf-win-x64/Contrepoint.Wpf.exe", 1, true), c[2])
  T.ok(c[3]:find("1.0.2/Contrepoint.Godot.exe", 1, true), c[3])
end)

T.test("launcher: an install's leftovers (.partial, .old<hex>) are never started", function()
  local root = T.tmp .. "/leftovers/app"
  touch(root .. "/1.0.3/app-godot-win-x64.partial/Contrepoint.Godot.exe")
  touch(root .. "/1.0.3/app-godot-win-x64.old0a1b2c3d/Contrepoint.Godot.exe")
  touch(root .. "/1.0.2/app-godot-win-x64/Contrepoint.Godot.exe")
  local c = launcher.programs_in({ root }, "win-x64")
  T.eq(1, #c, vim.inspect(c))
  T.ok(c[1]:find("1.0.2/app-godot-win-x64/Contrepoint.Godot.exe", 1, true), c[1])
end)

-- A whole install against a fake release on this machine: needs Python for the server and only runs where the build
-- is a zip that Windows' tar packs (native Windows).
local python = vim.fn.executable("python") == 1 and "python" or (vim.fn.executable("python3") == 1 and "python3" or nil)

--- Serves a fake release of 9.8.7 with one Godot build (its manifest SHA-256 replaced by `sha` when given), runs the
--- install into `lad`, and returns the program installed (nil when it failed) and the archive's name.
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
  end, 10000, "hash")
  local files = { { name = zip_name, kind = "app-godot", platform = "win-x64", size = vim.uv.fs_stat(zip).size, sha256 = sha or hash, url = "http://127.0.0.1/x" } }
  vim.fn.mkdir(site .. "/releases/latest/download", "p")
  vim.fn.mkdir(site .. "/releases/download/v9.8.7", "p")
  vim.fn.writefile({ vim.json.encode({ schema = 1, version = "9.8.7", files = files }) }, site .. "/releases/latest/download/contrepoint-manifest.json")
  vim.uv.fs_copyfile(zip, site .. "/releases/download/v9.8.7/" .. zip_name)

  local port = 18000 + (vim.uv.os_getpid() % 1000)
  local server = vim.system({ python, "-m", "http.server", tostring(port), "--bind", "127.0.0.1", "--directory", site })
  vim.wait(1500)
  local old_env, old_lad = vim.env.WB_RELEASE_BASE_URL, vim.env.LOCALAPPDATA
  vim.env.WB_RELEASE_BASE_URL = "http://127.0.0.1:" .. port .. "/releases/download"
  vim.env.LOCALAPPDATA = lad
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
  vim.env.WB_RELEASE_BASE_URL, vim.env.LOCALAPPDATA = old_env, old_lad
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
  local program, zip_name = install_from_fake_release("rel-ok", lad)
  T.ok(program and program:find("Neovim/app/9.8.7/app-godot-win-x64/", 1, true), tostring(program))
  T.eq(program, launcher.candidates(lad)[1])
  T.eq(nil, vim.uv.fs_stat(lad .. "/Contrepoint/Neovim/download/" .. zip_name), "the download is removed")
  T.eq(nil, vim.uv.fs_stat(lad .. "/Contrepoint/Neovim/app/9.0.0"), "the older version is removed")
end)

T.test("install: a file that does not match its SHA-256 is deleted and nothing is installed", function()
  if not windows_with_python() then
    return
  end
  local lad = T.tmp .. "/lad4"
  local log = require("contrepoint.log")
  local first = #log.lines
  local program, zip_name = install_from_fake_release("rel-bad", lad, string.rep("0", 64))
  T.eq(nil, program)
  local said = table.concat(vim.list_slice(log.lines, first + 1), "\n")
  T.ok(said:find("does not match its checksum", 1, true), "the reason is the checksum: " .. said)
  T.eq(nil, vim.uv.fs_stat(lad .. "/Contrepoint/Neovim/download/" .. zip_name), "the download is deleted")
  T.eq(nil, vim.uv.fs_stat(lad .. "/Contrepoint/Neovim/app/9.8.7"), "nothing unpacked")
  T.eq(0, #launcher.candidates(lad))
end)

T.test("install: older versions go after an install, but not the one whose app is running", function()
  local root = T.tmp .. "/clean"
  touch(root .. "/app/1.0.0/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(root .. "/app/1.0.1/app-godot-win-x64/Contrepoint.Godot.exe")
  touch(root .. "/app/2.0.0/app-godot-win-x64/Contrepoint.Godot.exe")
  -- as Windows lists it: backslashes, another case
  local running = { ((root .. "/APP/1.0.1/app-godot-win-x64/Contrepoint.Godot.exe"):gsub("/", "\\")) }
  local removed, kept = install.remove_old_versions(root, "2.0.0", running)
  T.eq({ "1.0.0" }, removed)
  T.eq({ "1.0.1" }, kept)
  T.ok(vim.uv.fs_stat(root .. "/app/2.0.0"), "the new version stays")
  T.ok(vim.uv.fs_stat(root .. "/app/1.0.1"), "the running version stays")
end)

T.test("install: a running app is listed from Windows with its program", function()
  if not config.is_windows() then
    print("skip   running apps: native Windows only")
    return
  end
  local dir = T.tmp .. "/run/app/1.0.0/app-godot-win-x64"
  vim.fn.mkdir(dir, "p")
  local program = dir .. "/Contrepoint.Godot.exe"
  vim.uv.fs_copyfile((vim.env.SystemRoot or "C:/Windows") .. "/System32/PING.EXE", program)
  local proc = vim.system({ program, "-n", "15", "127.0.0.1" })
  vim.wait(1000)
  local listed
  install.running_programs(function(p)
    listed = p or false
  end)
  T.wait(function()
    return listed ~= nil
  end, 15000, "listed")
  local removed, kept = install.remove_old_versions(T.tmp .. "/run", "2.0.0", listed or {})
  proc:kill(9)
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
  local ok, err = install.move_into_place(target .. ".partial", target)
  T.eq(true, ok, tostring(err))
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
  local ok, res, err = pcall(install.move_into_place, partial, target)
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

T.test("install: a first install moves the build into place", function()
  local target = T.tmp .. "/swap-new/app/1.2.3/app-godot-win-x64"
  touch(target .. ".partial/new.txt")
  T.eq(true, (install.move_into_place(target .. ".partial", target)))
  T.ok(vim.uv.fs_stat(target .. "/new.txt"))
  T.eq(nil, vim.uv.fs_stat(target .. ".partial"))
end)
