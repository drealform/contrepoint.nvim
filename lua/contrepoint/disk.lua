-- What each buffer last saw of its file on disk. A save for the app must not meet Neovim's "The file has been changed
-- since reading it!!! Do you really want to write to it (y/n)?": that holds the request until someone answers, and a
-- yes would overwrite whatever changed the file. Such a save is refused instead; the user reloads or saves by hand.
local M = {}

local seen = {} ---@type table<integer, { sec: integer, nsec: integer, size: integer }>

local function stat(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return nil
  end
  return vim.uv.fs_stat(name)
end

--- Notes the file as it is now: the buffer was just read from it or written to it.
function M.remember(buf)
  local s = stat(buf)
  seen[buf] = s and { sec = s.mtime.sec, nsec = s.mtime.nsec, size = s.size } or nil
end

function M.forget(buf)
  seen[buf] = nil
end

--- True when the buffer's file changed on disk since the buffer last read or wrote it. False when that is unknown
--- (a buffer read before the plugin was set up) or the file is gone (writing then recreates it, without a question).
function M.changed(buf)
  local was = seen[buf]
  if not was then
    return false
  end
  local s = stat(buf)
  if not s then
    return false
  end
  return s.mtime.sec ~= was.sec or s.mtime.nsec ~= was.nsec or s.size ~= was.size
end

--- Follows every file buffer from now on; the ones already loaded are taken as they are on disk now.
function M.setup(group)
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost", "FileChangedShellPost", "BufFilePost" }, {
    group = group,
    callback = function(ev)
      M.remember(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      M.forget(ev.buf)
    end,
  })
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and seen[buf] == nil then
      M.remember(buf)
    end
  end
end

return M
