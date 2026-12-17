-- Paths as the plugin sends and receives them. The plugin never translates between systems (the app maps WSL
-- paths); on native Windows it sends backslash paths, elsewhere the normalized POSIX path.
local M = {}

local is_windows = vim.fn.has("win32") == 1

--- Absolute, normalized path with forward slashes (Neovim's view).
function M.normalize(path)
  if path == nil or path == "" then
    return path
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  abs = vim.fs.normalize(abs)
  if #abs > 1 and abs:sub(-1) == "/" and not abs:match("^%a:/$") then
    abs = abs:sub(1, -2)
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
