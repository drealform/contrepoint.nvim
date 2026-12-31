-- vim.diagnostic as the protocol's Diagnostic records: 0-based line, UTF-16 column, severity as a word.
local paths = require("contrepoint.paths")
local text = require("contrepoint.text")

local M = {}

-- Buffers some diagnostic source (a linter, a language server) has published for, even an empty list, and their
-- filetypes: a buffer of such a filetype not yet linted (a file just created) is still served, its linter may run on
-- save.
local published = {}
local published_ft = {}
local group = vim.api.nvim_create_augroup("contrepoint.diagnostics", { clear = true })
vim.api.nvim_create_autocmd("DiagnosticChanged", {
  group = group,
  callback = function(ev)
    published[ev.buf] = true
    local ok, ft = pcall(function()
      return vim.bo[ev.buf].filetype
    end)
    if ok and ft ~= "" then
      published_ft[ft] = true
    end
  end,
})
vim.api.nvim_create_autocmd("BufWipeout", {
  group = group,
  callback = function(ev)
    published[ev.buf] = nil
  end,
})

local get_clients = vim.lsp.get_clients or vim.lsp.get_active_clients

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

--- True when something can report diagnostics for `buf`: a language server is attached, or a source has published
--- for it or for another buffer of its filetype (now, or since the plugin loaded).
function M.has_source(buf)
  if published[buf] or published_ft[vim.bo[buf].filetype] or #get_clients({ bufnr = buf }) > 0 then
    return true
  end
  return #vim.diagnostic.get(buf) > 0
end

--- Whether this Neovim can restart language servers (`:lsp restart`, Neovim 0.12+).
function M.can_restart_servers()
  return vim.fn.exists(":lsp") == 2
end

--- Restarts the language servers of the buffers that show errors: a server can miss a file just created and report
--- errors that are not there. True when a restart began.
function M.restart_servers()
  if not M.can_restart_servers() then
    return false
  end
  local names = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_loaded(buf)
      and paths.is_file_buffer(buf)
      and #vim.diagnostic.get(buf, { severity = vim.diagnostic.severity.ERROR }) > 0
    then
      for _, client in ipairs(get_clients({ bufnr = buf })) do
        names[client.name] = true
      end
    end
  end
  local restarted = false
  for name in pairs(names) do
    restarted = pcall(vim.cmd, "lsp restart " .. vim.fn.escape(name, " \\")) or restarted
  end
  return restarted
end

--- One file's diagnostics; empty when no loaded buffer holds it.
function M.for_file(path)
  local buf = paths.find_buffer(path, true)
  if not buf then
    return {}
  end
  return convert(buf, vim.diagnostic.get(buf))
end

--- The answer to editor/getFileDiagnostics: the list, or { diagnostics = {}, noSource = true } when nothing can report
--- diagnostics for the file (no language server, no linter; or no loaded buffer holds it and no source has published
--- for its filetype), so the app need not wait
--- for any. Older apps read that object as an empty list.
function M.answer_for_file(path)
  local buf = paths.find_buffer(path, true)
  if not buf then
    local ft = vim.filetype.match({ filename = paths.normalize(path) })
    return ft and published_ft[ft] and {} or { diagnostics = {}, noSource = true }
  end
  if not M.has_source(buf) then
    return { diagnostics = {}, noSource = true }
  end
  return convert(buf, vim.diagnostic.get(buf))
end

return M
