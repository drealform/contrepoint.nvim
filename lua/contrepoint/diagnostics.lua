-- vim.diagnostic as the protocol's Diagnostic records: 0-based line, UTF-16 column, severity as a word.
local paths = require("contrepoint.paths")
local text = require("contrepoint.text")

local M = {}

local severities = {
  [vim.diagnostic.severity.ERROR] = "error",
  [vim.diagnostic.severity.WARN] = "warning",
  [vim.diagnostic.severity.INFO] = "information",
}

local function convert(buf, diags)
  local out = {}
  local path = paths.of_buffer(buf)
  local line_cache = {}
  for _, d in ipairs(diags) do
    local severity = severities[d.severity]
    if severity then -- hints are not problems
      local line = line_cache[d.lnum]
      if line == nil then
        line = vim.api.nvim_buf_get_lines(buf, d.lnum, d.lnum + 1, false)[1] or ""
        line_cache[d.lnum] = line
      end
      local code = d.code
      if code ~= nil then
        code = tostring(code)
      end
      out[#out + 1] = {
        filePath = path,
        line = d.lnum,
        column = text.byte_to_utf16(line, d.col or 0),
        severity = severity,
        code = code == nil and vim.NIL or code,
        message = d.message or "",
      }
    end
  end
  return out
end

--- Every file buffer's diagnostics.
function M.all()
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and paths.is_file_buffer(buf) then
      vim.list_extend(out, convert(buf, vim.diagnostic.get(buf)))
    end
  end
  return out
end

--- One file's diagnostics; empty when no loaded buffer holds it.
function M.for_file(path)
  local buf = paths.find_buffer(path, true)
  if not buf then
    return {}
  end
  return convert(buf, vim.diagnostic.get(buf))
end

return M
