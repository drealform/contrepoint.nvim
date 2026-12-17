-- Opens a file for an app request without Neovim stopping to ask. A swap file (the file is open in another Neovim, or
-- one crashed) would show the "ATTENTION" prompt, which holds the request until someone answers it. The open is
-- cancelled instead and the app told why: nothing is opened over another Neovim's unsaved work.
local M = {}

--- The message for a file whose swap file stopped the open.
function M.swap_message(path, swapname)
  return string.format(
    "Neovim has a swap file for %s (%s): the file is open in another Neovim, or one crashed. Open it in Neovim yourself "
      .. "to recover it or delete the swap file, then try again.",
    path, swapname or "?")
end

--- Runs `cmd` (an Ex command taking a file, such as "drop" or "rightbelow vsplit") on `path`, without the file-info
--- message. Errors when a swap file stopped it. A choice already made (another plugin's SwapExists handler, or
--- 'shortmess' holding A, which edits without asking) is left as it is.
function M.edit(cmd, path)
  local stopped
  local group = vim.api.nvim_create_augroup("ContrepointSwapCheck", { clear = true })
  vim.api.nvim_create_autocmd("SwapExists", {
    group = group,
    callback = function()
      if vim.v.swapchoice ~= "" or vim.o.shortmess:find("A", 1, true) then
        return
      end
      stopped = vim.v.swapname
      vim.v.swapchoice = "q"
    end,
  })
  local win, previous = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  local previous_name = vim.api.nvim_buf_get_name(previous)
  local existed = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    existed[buf] = true
  end
  local ok, err = pcall(vim.cmd, "silent " .. cmd .. " " .. vim.fn.fnameescape(path))
  pcall(vim.api.nvim_del_augroup_by_id, group)
  if stopped then
    -- Neovim names a buffer after the file before asking (an empty one it reuses, or a new one), and the window may be
    -- left on a new empty buffer. Such a buffer holds nothing yet bears the file's name, so writing it would empty the
    -- file: the window shows what it did, the reused buffer gets its old name back, and every buffer this call made
    -- (none holds a change) goes.
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(previous) and vim.api.nvim_win_get_buf(win) ~= previous then
      pcall(vim.api.nvim_win_set_buf, win, previous)
    end
    if vim.api.nvim_buf_is_valid(previous) and vim.api.nvim_buf_get_name(previous) ~= previous_name then
      if previous_name == "" then
        pcall(vim.api.nvim_buf_call, previous, function()
          vim.cmd("silent! keepalt 0file")
        end)
      else
        pcall(vim.api.nvim_buf_set_name, previous, previous_name)
      end
    end
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if not existed[buf] and buf ~= previous and not vim.bo[buf].modified then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    error(M.swap_message(path, stopped), 0)
  end
  if not ok then
    error(err, 0)
  end
end

return M
