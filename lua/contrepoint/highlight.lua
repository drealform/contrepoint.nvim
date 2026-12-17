-- One highlight at a time: the range the armed change targets.
local text = require("contrepoint.text")

local M = {}

M.ns = vim.api.nvim_create_namespace("contrepoint")
M.current = nil ---@type { buf: integer, id: integer }|nil

local groups = { change = "ContrepointChange", delete = "ContrepointDelete" }

function M.define_groups()
  vim.api.nvim_set_hl(0, "ContrepointChange", { link = "DiffChange", default = true })
  vim.api.nvim_set_hl(0, "ContrepointDelete", { link = "DiffDelete", default = true })
end

function M.clear()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    end
  end
  M.current = nil
end

--- Highlights `range` (protocol positions) in `buf`, replacing any other highlight; nil range clears.
function M.set(buf, range, kind)
  M.clear()
  if range == nil or buf == nil then
    return
  end
  local group = groups[kind] or groups.change
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local eol = text.final_eol(buf)
  local sr, sc = text.to_byte_pos(lines, eol, range.start)
  local er, ec = text.to_byte_pos(lines, eol, range["end"])
  if not sr then
    return
  end
  if not er or er < sr or (er == sr and ec < sc) then
    er, ec = sr, sc
  end
  local n = #lines
  -- Extmarks live on real lines; the line after a final line ending becomes the end of the last line.
  if sr >= n then
    sr, sc = n - 1, #lines[n]
  end
  if er >= n then
    er, ec = n - 1, #lines[n]
  end
  local opts
  if sr == er and sc == ec then
    -- An insertion point: mark the whole line.
    opts = { line_hl_group = group, priority = 200 }
  else
    opts = { end_row = er, end_col = ec, hl_group = group, hl_eol = true, priority = 200 }
  end
  local ok, id = pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, sr, sc, opts)
  if ok then
    M.current = { buf = buf, id = id }
  end
end

--- The current highlight's range in byte positions (for tests and :Contrepoint status).
function M.get()
  if not M.current or not vim.api.nvim_buf_is_valid(M.current.buf) then
    return nil
  end
  local mark = vim.api.nvim_buf_get_extmark_by_id(M.current.buf, M.ns, M.current.id, { details = true })
  if not mark or #mark == 0 then
    return nil
  end
  return { buf = M.current.buf, row = mark[1], col = mark[2], end_row = mark[3].end_row, end_col = mark[3].end_col,
    group = mark[3].hl_group or mark[3].line_hl_group }
end

return M
