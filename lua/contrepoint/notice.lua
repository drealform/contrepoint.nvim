-- Shows a message without ever stopping the editor. Neovim's own vim.notify echoes the message, and one wider than
-- the command line opens the "Press ENTER" prompt: that holds the event loop (an app request waits for its answer)
-- and the key that ends it can end a Visual selection the app has just made. So, unless a plugin replaced vim.notify
-- (nvim-notify, snacks, noice: those never prompt), the message is shown on one line that fits, cut short when it
-- is longer; the whole text stays in :Contrepoint log. While code is selected Neovim writes "-- VISUAL --"
-- over that line ('showmode', on by default), so the message then stands in a small window above it until the
-- selection ends.
local M = {}

-- vim.notify as Neovim defines it, taken when this module first loads. A plugin that replaces vim.notify later is
-- seen as a replacement; one that replaced it earlier is taken for the built-in, which only costs the full text.
local builtin_notify = vim.notify

--- The message as one line of at most `width` display cells, ending in "…" when it was cut.
function M.fit(text, width)
  local line = vim.trim((tostring(text or "")):gsub("%s*\r?\n%s*", " "))
  width = math.max(width or 80, 10)
  if vim.fn.strdisplaywidth(line) <= width then
    return line
  end
  local n = vim.fn.strchars(line)
  local cut = math.min(n, width - 1)
  local head = vim.fn.strcharpart(line, 0, cut)
  while cut > 0 and vim.fn.strdisplaywidth(head) > width - 1 do
    cut = cut - 1
    head = vim.fn.strcharpart(line, 0, cut)
  end
  return head .. "…"
end

--- True when vim.notify is the built-in one, which can prompt.
function M.builtin()
  return vim.notify == builtin_notify
end

local float_win

local function close_float()
  if float_win and vim.api.nvim_win_is_valid(float_win) then
    pcall(vim.api.nvim_win_close, float_win, true)
  end
  float_win = nil
end

local function is_visual(mode)
  return mode:find("^[vV\22]") ~= nil
end

--- Shows `text` in a window above the message line that takes no focus, wrapped to at most a third of the screen, and
--- closes it when the selection ends.
local function show_float(text, hl)
  close_float()
  local line = vim.trim((text:gsub("%s*\r?\n%s*", " ")))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
  local win = vim.api.nvim_open_win(buf, false, {
    relative = "editor",
    anchor = "SW",
    row = vim.o.lines - vim.o.cmdheight - (vim.o.laststatus > 0 and 1 or 0),
    col = 0,
    width = math.max(math.min(vim.fn.strdisplaywidth(line), vim.o.columns), 1),
    height = 1,
    style = "minimal",
    border = "none",
    focusable = false,
    noautocmd = true,
    zindex = 200,
  })
  float_win = win
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].winhighlight = "NormalFloat:" .. hl
  local rows = vim.api.nvim_win_text_height(win, {}).all
  vim.api.nvim_win_set_height(win, math.max(1, math.min(rows, math.floor(vim.o.lines / 3))))
  vim.api.nvim_create_autocmd("ModeChanged", {
    group = vim.api.nvim_create_augroup("ContrepointNotice", { clear = true }),
    callback = function()
      if is_visual(vim.v.event.new_mode) then
        return
      end
      vim.schedule(function()
        if float_win == win then
          close_float()
        end
      end)
      return true
    end,
  })
end

--- Shows `text` at `level` on the next turn of the event loop, never with a prompt.
function M.show(text, level)
  text = tostring(text or "")
  level = level or vim.log.levels.INFO
  vim.schedule(function()
    if not M.builtin() then
      vim.notify(text, level, { title = "Contrepoint" })
      return
    end
    local hl = level >= vim.log.levels.ERROR and "ErrorMsg" or (level >= vim.log.levels.WARN and "WarningMsg" or "Normal")
    if is_visual(vim.fn.mode()) and pcall(show_float, text, hl) then
      return
    end
    -- One cell short of the free space: the last column would make Neovim scroll the message area.
    local width = (vim.v.echospace or vim.o.columns) - 1
    pcall(vim.api.nvim_echo, { { M.fit(text, width), hl } }, false, {})
  end)
end

return M
