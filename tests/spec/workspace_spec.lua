local workspace = require("contrepoint.workspace")
local config = require("contrepoint.config")
local paths = require("contrepoint.paths")

local function dir(rel)
  local d = T.tmp .. "/ws/" .. rel
  vim.fn.mkdir(d, "p")
  return paths.normalize(d)
end

local function file(rel, content)
  local path = T.tmp .. "/ws/" .. rel
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = assert(io.open(path, "wb"))
  f:write(content or "x\n")
  f:close()
  return path
end

--- Runs `fn` with `home` as the home folder and Neovim's folder at `cwd`, the given options, then restores all.
local function with(home, cwd, opts, fn)
  local saved = { HOME = vim.env.HOME, USERPROFILE = vim.env.USERPROFILE, cwd = vim.fn.getcwd(), options = config.options }
  vim.env.HOME, vim.env.USERPROFILE = home, home
  config.options = vim.tbl_deep_extend("force", vim.deepcopy(config.defaults), opts or {})
  vim.cmd("noautocmd cd " .. vim.fn.fnameescape(cwd))
  local ok, err = pcall(fn)
  vim.cmd("silent! %bwipeout!")
  vim.cmd("noautocmd cd " .. vim.fn.fnameescape(saved.cwd))
  vim.env.HOME, vim.env.USERPROFILE, config.options = saved.HOME, saved.USERPROFILE, saved.options
  if not ok then
    error(err, 0)
  end
end

local home = dir("home")
local repo = dir("repo/.git") and dir("repo")
dir("repo/src")
local plain = dir("plain")
local node = dir("node")
file("node/package.json", "{}\n")

T.test("the project is Neovim's folder, or the git root above it", function()
  with(home, repo .. "/src", nil, function()
    local project = workspace.resolve()
    T.eq(paths.key(repo), paths.key(project.root))
    T.eq("folder", project.source)
  end)
  with(home, plain, nil, function()
    local project = workspace.resolve()
    T.eq(paths.key(plain), paths.key(project.root))
  end)
end)

T.test("started in the home folder, the project comes from the current file's git root", function()
  with(home, home, nil, function()
    vim.cmd("edit " .. vim.fn.fnameescape(file("repo/src/calc.ts")))
    local project = workspace.resolve()
    T.eq(paths.key(repo), paths.key(project.root))
    T.eq("project marker", project.source)
  end)
end)

T.test("a file with only a project marker (package.json) gives that folder", function()
  with(home, home, nil, function()
    vim.cmd("edit " .. vim.fn.fnameescape(file("node/lib/index.js")))
    T.eq(paths.key(node), paths.key(workspace.resolve().root))
  end)
end)

T.test("the home folder with a file in no project: no project, and the reason says to :cd", function()
  with(home, home, nil, function()
    vim.cmd("edit " .. vim.fn.fnameescape(file("plain/notes.txt")))
    local project, why = workspace.resolve()
    T.eq(nil, project)
    T.ok(why:find("home folder", 1, true) ~= nil, why)
    T.ok(why:find(":cd", 1, true) ~= nil, why)
  end)
end)

T.test("a home folder that is itself a git repository (dotfiles) is still no project", function()
  local dotted = dir("dotted")
  dir("dotted/.git")
  with(dotted, dotted, nil, function()
    T.eq(nil, (workspace.resolve()))
  end)
end)

T.test("the home folder and file-system roots are too broad; a project folder is not", function()
  with(home, plain, nil, function()
    T.ok(workspace.too_broad(home), "home")
    if vim.fn.has("win32") == 1 then
      T.ok(workspace.too_broad("C:/"), "C:/")
      T.ok(workspace.too_broad("C:\\"), "C:\\")
    else
      T.ok(workspace.too_broad("/"), "/")
      T.ok(workspace.too_broad("/mnt/c"), "/mnt/c (WSL's view of a Windows drive)")
    end
    T.ok(not workspace.too_broad(repo), "repo")
  end)
end)

T.test("the root setting wins; a function returning nil falls through", function()
  with(home, home, { root = plain }, function()
    local project = workspace.resolve()
    T.eq(paths.key(plain), paths.key(project.root))
    T.eq("setting", project.source)
  end)
  with(home, repo, { root = function() return nil end }, function()
    T.eq("folder", workspace.resolve().source)
  end)
end)

T.test("a :cd to another project reconnects; :lcd, the same project and the home folder do not", function()
  local init = require("contrepoint")
  local state = require("contrepoint.state")
  local saved = { conn = state.conn, hello = state.hello_done, project = state.project, connect = init.connect,
    disconnect = init.disconnect }
  local calls = {}
  init.connect = function(opts)
    calls[#calls + 1] = "connect:" .. tostring(opts and opts.reason)
  end
  init.disconnect = function()
    calls[#calls + 1] = "disconnect"
  end
  local ok, err = pcall(function()
    with(home, repo, nil, function()
      state.conn, state.hello_done = { closed = false }, true
      state.project = workspace.resolve()

      init._on_dir_changed("window")
      vim.cmd("noautocmd cd " .. vim.fn.fnameescape(repo .. "/src"))
      init._on_dir_changed("global") -- still the same git root
      vim.cmd("noautocmd cd " .. vim.fn.fnameescape(home))
      init._on_dir_changed("global") -- no project: keeps the session
      T.eq({}, calls)

      vim.cmd("noautocmd cd " .. vim.fn.fnameescape(plain))
      init._on_dir_changed("tabpage")
      T.wait(function()
        return #calls == 2
      end, 1000, "disconnect, then connect")
      T.eq({ "disconnect", "connect:startup" }, calls)
    end)
  end)
  state.conn, state.hello_done, state.project = saved.conn, saved.hello, saved.project
  init.connect, init.disconnect = saved.connect, saved.disconnect
  if not ok then
    error(err, 0)
  end
end)

T.test("editor/openFolder answers first, then :cd's into the folder, and the DirChanged reconnects", function()
  local init = require("contrepoint")
  local state = require("contrepoint.state")
  local host = require("contrepoint.host")
  local rpc = require("contrepoint.rpc")
  local saved = { conn = state.conn, hello = state.hello_done, project = state.project, connect = init.connect,
    disconnect = init.disconnect }
  local calls = {}
  init.connect = function(opts)
    calls[#calls + 1] = "connect:" .. tostring(opts and opts.reason)
  end
  init.disconnect = function()
    calls[#calls + 1] = "disconnect"
  end
  -- The plugin's own DirChanged handler, as setup() registers it (unless an earlier spec ran setup()).
  local have, existing = pcall(vim.api.nvim_get_autocmds, { group = "contrepoint", event = "DirChanged" })
  local group
  if not have or #existing == 0 then
    group = vim.api.nvim_create_augroup("contrepoint_open_folder_spec", { clear = true })
    vim.api.nvim_create_autocmd("DirChanged", { group = group, callback = function(ev)
      init._on_dir_changed(ev.match)
    end })
  end
  local ok, err = pcall(function()
    with(home, repo .. "/src", nil, function()
      state.conn, state.hello_done = { closed = false }, true
      state.project = workspace.resolve()

      local missing = host.handlers["editor/openFolder"]({ path = plain .. "/missing" }, function()
        error("a missing folder is answered at once")
      end)
      T.eq(false, missing)

      local answers = {}
      local r = host.handlers["editor/openFolder"]({ path = plain }, function(v)
        answers[#answers + 1] = v
        T.eq({}, calls, "answered before the :cd")
      end)
      T.eq(rpc.ASYNC, r)
      T.eq({ true }, answers)
      T.wait(function()
        return #calls >= 2
      end, 1000, "disconnect, then connect: " .. vim.inspect(calls))
      T.eq({ "disconnect", "connect:startup" }, calls)
      T.eq(paths.key(plain), paths.key(workspace.current_dir()))
    end)
  end)
  if group then
    vim.api.nvim_del_augroup_by_id(group)
  end
  state.conn, state.hello_done, state.project = saved.conn, saved.hello, saved.project
  init.connect, init.disconnect = saved.connect, saved.disconnect
  if not ok then
    error(err, 0)
  end
end)
