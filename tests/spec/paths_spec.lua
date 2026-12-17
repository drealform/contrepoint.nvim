local paths = require("contrepoint.paths")

-- Neovim names a buffer by its real folder (macOS's temp folder sits behind /var -> /private/var), so the plugin's
-- paths must resolve symlinked folders the same way, or a path the app sends never matches the buffer that holds it.
-- Windows keeps names as typed, so these run only elsewhere.
local is_windows = vim.fn.has("win32") == 1

--- A real folder and a symlink to it under T.tmp; returns both, or nil on Windows.
local function linked(name)
  if is_windows then
    return nil
  end
  local real = T.tmp .. "/real-" .. name
  local link = T.tmp .. "/link-" .. name
  vim.fn.mkdir(real, "p")
  assert(vim.uv.fs_symlink(real, link))
  return vim.uv.fs_realpath(real), link
end

T.test("a file under a symlinked folder normalizes to the name Neovim gives its buffer", function()
  local real, link = linked("file")
  if not real then
    return
  end
  local f = assert(io.open(link .. "/a.txt", "w"))
  f:write("a\n")
  f:close()
  T.eq(real .. "/a.txt", paths.normalize(link .. "/a.txt"))
  vim.cmd("edit! " .. vim.fn.fnameescape(link .. "/a.txt"))
  local buf = vim.api.nvim_get_current_buf()
  T.eq(paths.key(vim.api.nvim_buf_get_name(buf)), paths.key(link .. "/a.txt"))
  T.eq(buf, paths.find_buffer(link .. "/a.txt"))
  vim.cmd("bwipeout! " .. buf)
end)

T.test("a symlinked folder resolves whole; a symlinked file keeps its own name", function()
  local real, link = linked("whole")
  if not real then
    return
  end
  T.eq(real, paths.normalize(link))
  local f = assert(io.open(real .. "/target.txt", "w"))
  f:write("t\n")
  f:close()
  assert(vim.uv.fs_symlink(real .. "/target.txt", real .. "/alias.txt"))
  T.eq(real .. "/alias.txt", paths.normalize(link .. "/alias.txt"))
end)

T.test("a path that does not exist yet resolves its nearest existing folder", function()
  local real, link = linked("missing")
  if not real then
    return
  end
  T.eq(real .. "/new/deeper/b.txt", paths.normalize(link .. "/new/deeper/b.txt"))
  T.eq("/", paths.normalize("/"))
end)
