-- Messages, confirmations and the diff view. Nothing here blocks the editor.
local M = {}

--- An app message (editor/showMessage): answered at once, shown on one line, never with a "Press ENTER" prompt
--- that would hold the editor and could end the selection the app just made. The whole text goes to the log.
function M.show_message(message, is_warning)
  local text = tostring(message or "")
  local level = is_warning and vim.log.levels.WARN or vim.log.levels.INFO
  require("contrepoint.log").record(level, "app: " .. text)
  -- The app's messages mostly name Contrepoint already; once is enough on a line that has to fit.
  local shown = text:match("^%s*[Cc]ontrepoint") and text or ("Contrepoint: " .. text)
  require("contrepoint.notice").show(shown, level)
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
  -- `idx` is the item's 1-based index (nil: closed); the item and its index go back, as vim.ui.select's callback has them.
  local function finish(idx)
    if done then
      return
    end
    done = true
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    local choice = idx and items[idx] or nil
    on_choice(choice, choice ~= nil and idx or nil)
  end
  local function pick_cursor()
    local row = vim.api.nvim_win_get_cursor(win)[1]
    finish(row - first_item + 1)
  end
  local map = function(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  map("<CR>", pick_cursor)
  for i = 1, #items do
    map(tostring(i), function()
      finish(i)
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

--- Shows `items` as a question and calls `on_choice(item_or_nil, index_or_nil)` once; returns at once.
local function ask(question, items, kind, on_choice)
  if vim.ui.select ~= builtin_select then
    local ok = pcall(vim.ui.select, items, { prompt = question, kind = kind }, on_choice)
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

--- Asks the user; `cb(true)` when they chose `confirm_label`, `cb(false)` otherwise. Returns at once.
function M.confirm(question, confirm_label, decline_label, cb)
  confirm_label = confirm_label or "Yes"
  decline_label = decline_label or "No"
  local answered = false
  ask(question, { confirm_label, decline_label }, "contrepoint.confirm", function(choice)
    if answered then
      return
    end
    answered = true
    cb(choice == confirm_label)
  end)
end

--- Asks the user to pick one of `options`; `cb(index)` with the 0-based index, or `cb(nil)` when they close the
--- question without choosing. Returns at once.
function M.choose(question, options, cb)
  local items = {}
  for i, option in ipairs(options) do
    items[i] = tostring(option)
  end
  local answered = false
  -- The picker may hand back the item or its index; two options may read alike, so the index is what counts.
  ask(question, items, "contrepoint.choose", function(choice, idx)
    if answered then
      return
    end
    answered = true
    if choice == nil then
      return cb(nil)
    end
    if type(idx) ~= "number" or items[idx] ~= choice then
      idx = nil
      for i, item in ipairs(items) do
        if item == choice then
          idx = i
          break
        end
      end
    end
    cb(idx and idx - 1 or nil)
  end)
end

--- A file path for :edit, or an error. A name with a scheme is not a file to :edit: term://cmd runs cmd, and netrw
--- fetches scp://, http:// and the like. A leading + would run an Ex command; blanks before either change nothing.
local function file_to_edit(path)
  -- A control character (a line break) would end the Ex command and start another.
  if type(path) ~= "string" or path == "" or path:match("^%s*%a[%w+.-]*://") or path:match("^%s*%+")
    or path:find("%c") then
    error("not a file path: " .. tostring(path))
  end
  return require("contrepoint.paths").normalize(path)
end

--- Opens two files side by side in a new tab page, in diff mode, each window labelled.
function M.show_diff(left, right, title, left_label, right_label)
  left, right = file_to_edit(left), file_to_edit(right)
  local open = require("contrepoint.open")
  vim.cmd("tabnew")
  local tab = vim.api.nvim_get_current_tabpage()
  -- A file stopped by its swap file leaves no half-made tab page behind.
  local left_win
  local ok, err = pcall(function()
    open.edit("edit", left)
    left_win = vim.api.nvim_get_current_win()
    vim.cmd("diffthis")
    open.edit("vsplit", right, "belowright")
  end)
  if not ok then
    pcall(vim.cmd, "silent! tabclose")
    error(err, 0)
  end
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
