-- Messages, confirmations and the diff view. Nothing here blocks the editor.
local M = {}

function M.show_message(message, is_warning)
  vim.notify(tostring(message or ""), is_warning and vim.log.levels.WARN or vim.log.levels.INFO, { title = "Contrepoint" })
end

-- The built-in vim.ui.select waits in inputlist(), which holds the event loop; a small floating picker is used
-- instead unless a plugin (telescope, fzf-lua, snacks, dressing, ...) replaced vim.ui.select.
local builtin_select = vim.ui.select

local function float_select(question, items, on_choice)
  local lines = vim.split(tostring(question or ""), "\r?\n")
  local first_item = #lines + 2
  lines[#lines + 1] = ""
  for i, item in ipairs(items) do
    lines[#lines + 1] = string.format(" %d. %s", i, (item:gsub("\n", " ")))
  end
  local width = 0
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  width = math.min(math.max(width + 2, 30), math.max(vim.o.columns - 4, 10))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local height = #lines
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(math.floor((vim.o.lines - height) / 2) - 1, 0),
    col = math.max(math.floor((vim.o.columns - width) / 2), 0),
    style = "minimal",
    border = "rounded",
    title = " Contrepoint ",
    title_pos = "center",
  })
  vim.wo[win].cursorline = true
  pcall(vim.api.nvim_win_set_cursor, win, { first_item, 0 })

  local done = false
  local function finish(choice)
    if done then
      return
    end
    done = true
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    on_choice(choice)
  end
  local function pick_cursor()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    finish(items[row - first_item + 1])
  end
  local map = function(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  map("<CR>", pick_cursor)
  for i = 1, #items do
    map(tostring(i), function()
      finish(items[i])
    end)
  end
  map("q", function()
    finish(nil)
  end)
  map("<Esc>", function()
    finish(nil)
  end)
  vim.api.nvim_create_autocmd({ "WinClosed", "BufWipeout" }, {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(function()
        finish(nil)
      end)
    end,
  })
  return finish
end

--- Asks the user; `cb(true)` when they chose `confirm_label`, `cb(false)` otherwise. Returns at once.
function M.confirm(question, confirm_label, decline_label, cb)
  confirm_label = confirm_label or "Yes"
  decline_label = decline_label or "No"
  local items = { confirm_label, decline_label }
  local answered = false
  local function on_choice(choice)
    if answered then
      return
    end
    answered = true
    cb(choice == confirm_label)
  end
  if vim.ui.select ~= builtin_select then
    local ok = pcall(vim.ui.select, items, { prompt = question, kind = "contrepoint.confirm" }, on_choice)
    if ok then
      return
    end
  end
  local ok, err = pcall(float_select, question, items, on_choice)
  if not ok then
    require("contrepoint.log").warn("Could not ask: %s", tostring(err))
    on_choice(nil)
  end
end

--- Opens two files side by side in a new tab page, in diff mode, each window labelled.
function M.show_diff(left, right, title, left_label, right_label)
  vim.cmd("tabnew")
  local tab = vim.api.nvim_get_current_tabpage()
  vim.cmd("edit " .. vim.fn.fnameescape(left))
  local left_win = vim.api.nvim_get_current_win()
  vim.cmd("diffthis")
  vim.cmd("rightbelow vsplit " .. vim.fn.fnameescape(right))
  local right_win = vim.api.nvim_get_current_win()
  vim.cmd("diffthis")
  local function bar(label)
    local s = (title and title ~= "") and (title .. " — " .. (label or "")) or (label or "")
    return s:gsub("%%", "%%%%")
  end
  vim.wo[left_win].winbar = bar(left_label)
  vim.wo[right_win].winbar = bar(right_label)
  vim.t[tab].contrepoint_title = title
  return tab
end

return M
