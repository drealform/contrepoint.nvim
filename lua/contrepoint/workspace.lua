-- Which folder is the project: the one the app maps, plans in and changes files in.
--
-- Neovim has no project of its own. Its current directory (tab-local :tcd, else the global :cd) is the closest thing,
-- and project plugins (vim-rooter, project.nvim) and sessions set it; the project is that folder's git root, else the
-- folder itself. A home folder or a file-system root is never a project: started from there (nvim C:\path\to\file),
-- the project comes from the current file instead (its language server's root, else the nearest project marker), and
-- with none the app is not connected rather than handed the whole home folder.
local config = require("contrepoint.config")
local paths = require("contrepoint.paths")

local M = {}

-- Files that mark a project's root, after .git (which is looked for first).
local MARKERS = {
  "package.json", "Cargo.toml", "go.mod", "pyproject.toml", "setup.py", "pom.xml", "build.gradle", "build.gradle.kts",
  "composer.json", "Gemfile", "mix.exs", "deno.json",
}

local function is_marker(name)
  if vim.tbl_contains(MARKERS, name) then
    return true
  end
  return name:match("%.slnx?$") ~= nil
end

--- True when `dir` is too broad to be a project: the home folder, a drive or file-system root (/mnt/c in WSL too).
function M.too_broad(dir)
  if not dir or dir == "" then
    return true
  end
  local key = paths.key(dir)
  local home = vim.uv.os_homedir()
  if home and home ~= "" and paths.key(home) == key then
    return true
  end
  local n = paths.normalize(dir)
  return n == "/" or n:match("^%a:/?$") ~= nil or n:match("^/mnt/%a/?$") ~= nil or vim.fs.dirname(n) == n
end

--- The git root at or above `dir`, or nil.
function M.git_root(dir)
  local git = vim.fs.find(".git", { path = dir, upward = true, limit = 1 })[1]
  return git and vim.fs.dirname(git) or nil
end

--- Neovim's current directory: the current tab's (:tcd) or the global one.
function M.current_dir()
  return paths.normalize(vim.fn.getcwd(-1, 0))
end

--- A language server's root for the current buffer, or nil.
local function lsp_root(buf)
  local ok, clients = pcall(vim.lsp.get_clients, { bufnr = buf })
  if not ok then
    return nil
  end
  for _, client in ipairs(clients) do
    for _, folder in ipairs(client.workspace_folders or {}) do
      local dir = folder.name or (folder.uri and vim.uri_to_fname(folder.uri))
      if dir and not M.too_broad(dir) then
        return paths.normalize(dir)
      end
    end
    local dir = client.root_dir or (client.config and client.config.root_dir)
    if type(dir) == "string" and not M.too_broad(dir) then
      return paths.normalize(dir)
    end
  end
  return nil
end

--- The project of the current buffer's file from its markers (.git first), or nil.
local function marker_root(buf)
  if not paths.is_file_buffer(buf) then
    return nil
  end
  for _, markers in ipairs({ { ".git" }, is_marker }) do
    local dir = vim.fs.root(buf, markers)
    if dir and not M.too_broad(dir) then
      return paths.normalize(dir)
    end
  end
  return nil
end

--- The `root` setting: a path, or a function returning one (or nil to fall through).
local function setting_root()
  local root = config.options.root
  if type(root) == "function" then
    local ok, value = pcall(root)
    root = ok and value or nil
  end
  if type(root) == "string" and root ~= "" then
    return paths.normalize(vim.fn.expand(root))
  end
  return nil
end

---@class contrepoint.Project
---@field root string The project folder (normalized).
---@field source "setting"|"folder"|"language server"|"project marker" Where it came from.

--- The project, or nil and a one-line reason (no project could be found).
---@return contrepoint.Project|nil, string|nil
function M.resolve()
  local root = setting_root()
  if root then
    return { root = root, source = "setting" }
  end
  local cwd = M.current_dir()
  local folder = M.git_root(cwd) or cwd
  if not M.too_broad(folder) then
    return { root = paths.normalize(folder), source = "folder" }
  end
  local buf = vim.api.nvim_get_current_buf()
  root = lsp_root(buf)
  if root then
    return { root = root, source = "language server" }
  end
  root = marker_root(buf)
  if root then
    return { root = root, source = "project marker" }
  end
  -- Short enough to fit the command line whole: the advice must not be the part that is cut.
  local what = (vim.uv.os_homedir() and paths.key(vim.uv.os_homedir()) == paths.key(cwd)) and "your home folder" or cwd
  return nil, string.format("no project (Neovim is in %s). :cd into your project, or set root.", what)
end

--- The project as the protocol's workspace: { roots, name }.
function M.to_workspace(project)
  local wire = paths.to_wire(project.root)
  local name = vim.fs.basename(project.root)
  if name == nil or name == "" then
    name = wire
  end
  return { roots = { wire }, name = name }
end

--- True when two projects are the same folder.
function M.same(a, b)
  return a ~= nil and b ~= nil and paths.key(a.root) == paths.key(b.root)
end

return M
