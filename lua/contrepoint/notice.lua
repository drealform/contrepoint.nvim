-- Shows a message without ever stopping the editor. Neovim's own vim.notify echoes the message, and one wider than
-- the command line opens the "Press ENTER" prompt: that holds the event loop (an app request waits for its answer)
-- and the key that ends it can end a Visual selection the app has just made. So, unless a plugin replaced vim.notify
-- (nvim-notify, snacks, noice: those never prompt), the message is shown on one line that fits, cut short when it
-- is longer; the whole text stays in :Contrepoint log.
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
    -- One cell short of the free space: the last column would make Neovim scroll the message area.
    local width = (vim.v.echospace or vim.o.columns) - 1
    pcall(vim.api.nvim_echo, { { M.fit(text, width), hl } }, false, {})
  end)
end

return M
