-- A small in-memory log: every line is kept (up to a limit) for :Contrepoint log, and lines at or above the
-- configured level are also shown, on one line that never prompts (contrepoint.notice).
local M = {}

local MAX = 1000
M.lines = {}

local names = { [0] = "TRACE", "DEBUG", "INFO", "WARN", "ERROR", "OFF" }

--- Keeps the line for :Contrepoint log without showing it.
function M.record(level, msg)
  local line = string.format("%s %-5s %s", os.date("%H:%M:%S"), names[level] or tostring(level), msg)
  table.insert(M.lines, line)
  if #M.lines > MAX then
    table.remove(M.lines, 1)
  end
end

local function add(level, msg)
  M.record(level, msg)
  local ok, config = pcall(require, "contrepoint.config")
  local threshold = ok and config.options.log_level or vim.log.levels.WARN
  if level >= threshold then
    require("contrepoint.notice").show("Contrepoint: " .. msg, level)
  end
end

function M.debug(fmt, ...)
  add(vim.log.levels.DEBUG, select("#", ...) > 0 and string.format(fmt, ...) or fmt)
end

function M.info(fmt, ...)
  add(vim.log.levels.INFO, select("#", ...) > 0 and string.format(fmt, ...) or fmt)
end

function M.warn(fmt, ...)
  add(vim.log.levels.WARN, select("#", ...) > 0 and string.format(fmt, ...) or fmt)
end

function M.error(fmt, ...)
  add(vim.log.levels.ERROR, select("#", ...) > 0 and string.format(fmt, ...) or fmt)
end

--- Opens the log in a scratch buffer.
function M.show()
  vim.cmd("new")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  pcall(vim.api.nvim_buf_set_name, buf, "contrepoint://log")
  -- An entry may hold several lines (a traceback); a buffer line may not hold a newline.
  local lines = {}
  for _, entry in ipairs(M.lines) do
    vim.list_extend(lines, vim.split(entry, "\n", { plain = true }))
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, #lines > 0 and lines or { "(empty)" })
  vim.bo[buf].modifiable = false
end

return M
