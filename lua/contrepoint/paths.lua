-- Paths as the plugin sends and receives them. The plugin never translates between systems (the app maps WSL
-- paths); on native Windows it sends backslash paths, elsewhere the normalized POSIX path.
local M = {}

local is_windows = vim.fn.has("win32") == 1

--- The path with symlinks resolved the way Neovim names buffers: a folder is resolved whole; for a file only its
--- folder is, so a symlinked file keeps its own name. A path that does not exist yet resolves its nearest existing
--- folder and keeps the rest. Not on Windows, where Neovim keeps names as typed (a real path would also turn a
--- subst or mapped drive into another name).
local function resolve(abs)
  local real = vim.uv.fs_realpath(abs)
  if real then
    local stat = vim.uv.fs_stat(real)
    if stat and stat.type == "directory" then
      return real
    end
  end
  local rest = {}
  local dir = abs
  while true do
    local parent = vim.fs.dirname(dir)
    if parent == nil or parent == dir then
      return abs
    end
    table.insert(rest, 1, vim.fs.basename(dir))
    dir = parent
    local real_dir = vim.uv.fs_realpath(dir)
    if real_dir then
      return (real_dir == "/" and "" or real_dir) .. "/" .. table.concat(rest, "/")
    end
  end
end

--- Absolute, normalized path with forward slashes (Neovim's view, symlinked folders resolved).
function M.normalize(path)
  if path == nil or path == "" then
    return path
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  abs = vim.fs.normalize(abs)
  if #abs > 1 and abs:sub(-1) == "/" and not abs:match("^%a:/$") then
    abs = abs:sub(1, -2)
  end
  if not is_windows then
    abs = resolve(abs)
  end
  return abs
end

--- The comparison key: case-insensitive on Windows.
function M.key(path)
  local p = M.normalize(path)
  if p and is_windows then
    p = p:lower()
  end
  return p
end

--- The path as the protocol carries it.
function M.to_wire(path)
  local p = M.normalize(path)
  if p and is_windows then
    p = p:gsub("/", "\\")
  end
  return p
end

--- True for a buffer that holds a real file: a normal buffer with a name.
function M.is_file_buffer(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  if vim.bo[buf].buftype ~= "" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or name:match("^%a[%w+.-]*://") then
    return false
  end
  return true
end

--- The buffer that holds the file, or nil. Only loaded buffers when `loaded` is true.
function M.find_buffer(path, loaded)
  local key = M.key(path)
  if not key then
    return nil
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if M.is_file_buffer(buf) and M.key(vim.api.nvim_buf_get_name(buf)) == key then
      if not loaded or vim.api.nvim_buf_is_loaded(buf) then
        return buf
      end
    end
  end
  return nil
end

--- The wire path of a buffer.
function M.of_buffer(buf)
  return M.to_wire(vim.api.nvim_buf_get_name(buf))
end

return M
