local disk = require("contrepoint.disk")
local host = require("contrepoint.host")

local group = vim.api.nvim_create_augroup("contrepoint_disk_test", { clear = true })
disk.setup(group)

--- Writes `content` to `path` behind Neovim's back, with a file time Neovim has not seen.
local function change_on_disk(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
  local later = os.time() + 60
  assert(vim.uv.fs_utime(path, later, later))
end

T.test("a save for the app refuses a file changed on disk since Neovim read it, and leaves the file alone", function()
  local buf, wire = T.file("ondisk.txt", "one\n")
  local path = vim.api.nvim_buf_get_name(buf)
  change_on_disk(path, "changed elsewhere\n")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mine" })

  T.eq(false, host.handlers["editor/saveDocument"]({ filePath = wire }))
  T.eq("changed elsewhere\n", T.read(path))
  T.ok(vim.bo[buf].modified, "the buffer keeps its change")
  vim.bo[buf].modified = false
end)

T.test("a file unchanged on disk saves, and saves again after its own write", function()
  local buf, wire = T.file("steady.txt", "one\n")
  local path = vim.api.nvim_buf_get_name(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "two" })
  T.eq(true, host.handlers["editor/saveDocument"]({ filePath = wire }))
  T.eq("two\n", T.read(path))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "three" })
  T.eq(true, host.handlers["editor/saveDocument"]({ filePath = wire }))
  T.eq("three\n", T.read(path))
end)

T.test("a buffer read before the plugin was set up is saved as before", function()
  local buf, wire = T.file("unknown.txt", "one\n")
  disk.forget(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "two" })
  T.eq(true, host.handlers["editor/saveDocument"]({ filePath = wire }))
end)
