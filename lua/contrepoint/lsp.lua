-- Symbols, references and declaration files from the attached language servers. Everything is asynchronous with a
-- timeout; a nil answer (sent as null) means no server could answer.
local config = require("contrepoint.config")
local paths = require("contrepoint.paths")
local text = require("contrepoint.text")
local log = require("contrepoint.log")

local M = {}

local has_011 = vim.fn.has("nvim-0.11") == 1

local function client_request(client, method, params, handler, bufnr)
  if has_011 then
    return client:request(method, params, handler, bufnr)
  end
  return client.request(method, params, handler, bufnr)
end

local function client_cancel(client, id)
  pcall(function()
    if has_011 then
      client:cancel_request(id)
    else
      client.cancel_request(id)
    end
  end)
end

local function timeout_ms()
  return config.options.lsp_timeout_ms or 10000
end

--- Sends one request with a timeout; `cb(result_or_nil, answered)` runs once on the main loop. `answered` tells a
--- server's own null result (true) from an error, a timeout or a request that could not be sent (false).
function M.request(client, method, params, bufnr, cb, ms)
  local done = false
  local timer = vim.uv.new_timer()
  local req_id
  local function finish(result, answered)
    if done then
      return
    end
    done = true
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    cb(result, answered == true)
  end
  local ok, sent, id = pcall(client_request, client, method, params, function(err, result)
    if err then
      log.debug("%s from %s: %s", method, client.name, tostring(err.message or err))
      finish(nil)
    else
      finish(result, true)
    end
  end, bufnr)
  if not ok or not sent then
    finish(nil)
    return
  end
  req_id = id
  if done then
    -- the client answered synchronously: finish() already closed the timer
    return
  end
  timer:start(ms or timeout_ms(), 0, function()
    vim.schedule(function()
      if not done then
        log.debug("%s timed out on %s", method, client.name)
        if req_id then
          client_cancel(client, req_id)
        end
        finish(nil)
      end
    end)
  end)
end

local function clients_for(bufnr, method)
  local filter = { method = method }
  if bufnr then
    filter.bufnr = bufnr
  end
  return vim.lsp.get_clients(filter)
end

--- The buffer holding `path`, loaded (in the background when needed), once a client offering `method` is attached;
--- `cb(buf_or_nil, clients)`.
function M.with_buffer(path, method, cb, wait_ms)
  local buf = paths.find_buffer(path, true)
  if buf then
    -- Open in the editor: the server is attached or there is none for this buffer.
    local clients = clients_for(buf, method)
    cb(#clients > 0 and buf or nil, clients)
    return
  else
    local abs = paths.normalize(path)
    if vim.uv.fs_stat(abs) == nil then
      cb(nil, {})
      return
    end
    -- No server is running for this kind of file: loading it would only start one, too slowly to answer now.
    local ft = vim.filetype.match({ filename = abs })
    local any = false
    for _, c in ipairs(vim.lsp.get_clients({ method = method })) do
      local fts = c.config and c.config.filetypes
      if not fts or (ft and vim.tbl_contains(fts, ft)) then
        any = true
        break
      end
    end
    if not any then
      cb(nil, {})
      return
    end
    -- bufadd() returns a buffer already named so (listed, merely not loaded): that one is the user's and stays in
    -- the buffer list; only a buffer made here is kept out of it.
    local made = paths.find_buffer(abs, false) == nil
    buf = vim.fn.bufadd(abs)
    if made then
      vim.bo[buf].buflisted = false
      -- No swap file for a buffer only read here: another Neovim opening the file would find it and ask.
      vim.bo[buf].swapfile = false
    end
    -- bufload() never asks about a swap file already there (one of another Neovim's, or left by a crash): it loads
    -- the file anyway (:help bufload()), so nothing here waits on the ATTENTION prompt.
    pcall(vim.fn.bufload, buf)
  end
  local waited = 0
  local step = 100
  local limit = wait_ms or 3000
  local timer = vim.uv.new_timer()
  timer:start(step, step, function()
    vim.schedule(function()
      if timer:is_closing() then
        return
      end
      waited = waited + step
      local clients = vim.api.nvim_buf_is_valid(buf) and clients_for(buf, method) or {}
      if #clients > 0 or waited >= limit then
        timer:stop()
        timer:close()
        cb(#clients > 0 and buf or nil, clients)
      end
    end)
  end)
end

-- ---------------------------------------------------------------------------------------------------------------
-- Positions in a client's encoding
-- ---------------------------------------------------------------------------------------------------------------

local function encoding(client)
  return (client and client.offset_encoding) or "utf-16"
end

--- Converts a column from `enc` to UTF-16 using the line's text.
function M.column_to_utf16(line, col, enc)
  if enc == "utf-16" or line == nil then
    return col
  end
  local byte
  if enc == "utf-8" then
    byte = math.min(col, #line)
  else -- utf-32: code points
    byte = 0
    local i, n, cps = 1, #line, 0
    while i <= n and cps < col do
      local c = line:byte(i)
      local len = c < 0x80 and 1 or c < 0xC0 and 1 or c < 0xE0 and 2 or c < 0xF0 and 3 or 4
      i = i + len
      cps = cps + 1
    end
    byte = math.min(i - 1, n)
  end
  return text.byte_to_utf16(line, byte)
end

local function convert_range(range, lines, enc)
  local function pos(p)
    local line = lines and lines[p.line + 1]
    return { line = p.line, character = M.column_to_utf16(line, p.character, enc) }
  end
  return { start = pos(range.start), ["end"] = pos(range["end"]) }
end

-- ---------------------------------------------------------------------------------------------------------------
-- Document symbols
-- ---------------------------------------------------------------------------------------------------------------

local function range_contains(outer, inner)
  local function le(a, b)
    return a.line < b.line or (a.line == b.line and a.character <= b.character)
  end
  return le(outer.start, inner.start) and le(inner["end"], outer["end"])
end

--- LSP DocumentSymbol[] or SymbolInformation[] (in the client's encoding) as the protocol's DocumentSymbol[]:
--- kinds minus one, UTF-16 columns; a flat SymbolInformation list is nested by range containment.
function M.convert_symbols(result, lines, enc)
  if type(result) ~= "table" then
    return nil
  end
  enc = enc or "utf-16"
  if #result == 0 then
    return {}
  end
  local function convert_tree(sym)
    local children = {}
    for _, c in ipairs(sym.children or {}) do
      children[#children + 1] = convert_tree(c)
    end
    return {
      name = sym.name or "",
      detail = sym.detail or "",
      kind = (sym.kind or 1) - 1,
      range = convert_range(sym.range, lines, enc),
      selectionRange = convert_range(sym.selectionRange or sym.range, lines, enc),
      children = children,
    }
  end
  if result[1].location == nil then
    local out = {}
    for _, s in ipairs(result) do
      out[#out + 1] = convert_tree(s)
    end
    return out
  end
  -- SymbolInformation[]: rebuild the tree from ranges (outer symbols first).
  local flat = {}
  for i, s in ipairs(result) do
    local r = convert_range(s.location.range, lines, enc)
    flat[#flat + 1] = { idx = i, sym = {
      name = s.name or "",
      detail = s.containerName or "",
      kind = (s.kind or 1) - 1,
      range = r,
      selectionRange = r,
      children = {},
    } }
  end
  table.sort(flat, function(a, b)
    local ra, rb = a.sym.range, b.sym.range
    if ra.start.line ~= rb.start.line then
      return ra.start.line < rb.start.line
    end
    if ra.start.character ~= rb.start.character then
      return ra.start.character < rb.start.character
    end
    if ra["end"].line ~= rb["end"].line then
      return ra["end"].line > rb["end"].line
    end
    if ra["end"].character ~= rb["end"].character then
      return ra["end"].character > rb["end"].character
    end
    return a.idx < b.idx
  end)
  local roots, stack = {}, {}
  for _, e in ipairs(flat) do
    while #stack > 0 and not range_contains(stack[#stack].range, e.sym.range) do
      table.remove(stack)
    end
    if #stack > 0 then
      table.insert(stack[#stack].children, e.sym)
    else
      roots[#roots + 1] = e.sym
    end
    stack[#stack + 1] = e.sym
  end
  return roots
end

--- True while `buf` can still be read: not wiped or unloaded (as it may be by the time an asynchronous answer comes).
local function usable(buf)
  return buf ~= nil and vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf)
end

--- `cb(result, buf, client)`; the result is nil when no server answered or the buffer went away meanwhile. The
--- servers are asked in turn until one gives symbols (one may fail or time out while another, e.g. a linter's, has
--- none to give).
local function raw_symbols(path, cb)
  M.with_buffer(path, "textDocument/documentSymbol", function(buf, clients)
    if not usable(buf) or #clients == 0 then
      cb(nil)
      return
    end
    local params = { textDocument = { uri = vim.uri_from_bufnr(buf) } }
    local i = 0
    local function ask_next()
      i = i + 1
      local client = clients[i]
      if not client then
        cb(nil)
        return
      end
      M.request(client, "textDocument/documentSymbol", params, buf, function(result)
        if not usable(buf) then
          cb(nil)
        elseif result == nil then
          ask_next()
        else
          cb(result, buf, client)
        end
      end)
    end
    ask_next()
  end)
end

--- `cb(DocumentSymbol[] | nil)`.
function M.document_symbols(path, cb)
  raw_symbols(path, function(result, buf, client)
    if result == nil or not usable(buf) then
      cb(nil)
      return
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    cb(M.convert_symbols(result, lines, encoding(client)))
  end)
end

-- ---------------------------------------------------------------------------------------------------------------
-- Names and symbol paths
-- ---------------------------------------------------------------------------------------------------------------

--- A symbol name without parameter lists or generic arguments: "Foo(int)" and "Foo<T>" are "Foo".
function M.clean_name(name)
  name = tostring(name or "")
  name = name:gsub("%b()", ""):gsub("%b<>", ""):gsub("%b[]", "")
  return vim.trim(name)
end

--- "Ns.Type.Member" as segments.
function M.segments(path)
  local out = {}
  for seg in M.clean_name(path):gmatch("[^%.:]+") do
    seg = vim.trim(seg)
    if seg ~= "" then
      out[#out + 1] = seg
    end
  end
  return out
end

--- A workspace/symbol container as segments. Roslyn words it ("in Board (project Demo (net10.0))"): the name is the
--- last word of a segment, once the parentheses are gone.
function M.container_segments(container)
  local out = {}
  for _, seg in ipairs(M.segments(container)) do
    out[#out + 1] = seg:match("(%S+)$")
  end
  return out
end

--- True for a file on disk; a server also names documents of its own (Roslyn: roslyn-source-generated://...).
local function is_file_uri(uri)
  return type(uri) == "string" and uri:lower():match("^file:") ~= nil
end

local function ends_with(long, short)
  if #short > #long then
    return false
  end
  local off = #long - #short
  for i = 1, #short do
    if long[off + i] ~= short[i] then
      return false
    end
  end
  return true
end

--- True when a declaration path (segments from the document's symbol tree) names `wanted` (segments): the
--- declaration ends with the wanted path, or the wanted path adds namespaces the server leaves out of the tree
--- (then the declaration must still name at least a type and a member).
function M.path_matches(declared, wanted)
  if #wanted == 0 then
    return false
  end
  if ends_with(declared, wanted) then
    return true
  end
  return #declared >= 2 and ends_with(wanted, declared)
end

--- Every symbol in a raw LSP DocumentSymbol tree whose path matches; each as { sym = raw, path = segments }.
function M.find_in_tree(tree, wanted)
  local found = {}
  local function walk(nodes, prefix)
    for _, s in ipairs(nodes or {}) do
      local path = vim.list_extend(vim.deepcopy(prefix), M.segments(s.name))
      if M.path_matches(path, wanted) then
        found[#found + 1] = { sym = s, path = path }
      end
      walk(s.children, path)
    end
  end
  walk(tree, {})
  return found
end

-- ---------------------------------------------------------------------------------------------------------------
-- References
-- ---------------------------------------------------------------------------------------------------------------

local function read_lines(path, buf)
  if buf and vim.api.nvim_buf_is_loaded(buf) then
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and lines or {}
end

--- Byte column to a client encoding column.
local function byte_to_enc(line, col, enc)
  if enc == "utf-8" then
    return col
  elseif enc == "utf-32" then
    local _, count = line:sub(1, col):gsub("[^\128-\191]", "")
    return count
  end
  return text.byte_to_utf16(line, col)
end

--- A position on the symbol's name inside `range` (servers differ on whether a location covers the name or the
--- whole declaration).
local function name_position(uri, range, name, enc)
  local fname = vim.uri_to_fname(uri)
  local buf = paths.find_buffer(fname, true)
  local lines = read_lines(fname, buf)
  for row = range.start.line, math.min(range["end"].line, range.start.line + 50) do
    local line = lines[row + 1]
    if not line then
      break
    end
    local s = line:find(name, 1, true)
    while s do
      local before = s > 1 and line:sub(s - 1, s - 1) or ""
      local after = line:sub(s + #name, s + #name)
      if not before:match("[%w_]") and not after:match("[%w_]") then
        return { line = row, character = byte_to_enc(line, s - 1, enc) }
      end
      s = line:find(name, s + 1, true)
    end
  end
  return range.start
end

local function add_sites(acc, seen, locations, max_sites, exclude)
  for _, loc in ipairs(locations or {}) do
    if #acc >= max_sites then
      return
    end
    local uri = loc.uri or loc.targetUri
    local range = loc.range or loc.targetSelectionRange or loc.targetRange
    if is_file_uri(uri) and range then
      local fname = vim.uri_to_fname(uri)
      local key = paths.key(fname) .. ":" .. range.start.line
      if not seen[key] and not (exclude and exclude[key]) then
        seen[key] = true
        acc[#acc + 1] = { filePath = paths.to_wire(fname), line = range.start.line }
      end
    end
  end
end

--- Runs textDocument/references for each target ({ client, uri, position }) and unites the sites; nil when no request
--- was answered (the app takes an empty list as "no references", nil as "unknown").
local function references_for(targets, max_sites, cb)
  local acc, seen, exclude = {}, {}, {}
  local any_answered = false
  for _, t in ipairs(targets) do
    exclude[paths.key(vim.uri_to_fname(t.uri)) .. ":" .. t.position.line] = true
  end
  local i = 0
  local function next_target()
    i = i + 1
    local t = targets[i]
    if not t or #acc >= max_sites then
      cb(any_answered and acc or nil)
      return
    end
    local fname = vim.uri_to_fname(t.uri)
    local bufnr = paths.find_buffer(fname, true)
    local params = {
      textDocument = { uri = t.uri },
      position = t.position,
      context = { includeDeclaration = false },
    }
    M.request(t.client, "textDocument/references", params, bufnr, function(result, answered)
      any_answered = any_answered or answered
      add_sites(acc, seen, result, max_sites, exclude)
      next_target()
    end)
  end
  next_target()
end

--- workspace/symbol over every client offering it; `cb(list of { client, info })`.
local function workspace_symbols(query, cb)
  local clients = vim.lsp.get_clients({ method = "workspace/symbol" })
  if #clients == 0 then
    cb(nil)
    return
  end
  local all, pending = {}, #clients
  for _, client in ipairs(clients) do
    M.request(client, "workspace/symbol", { query = query }, nil, function(result)
      for _, info in ipairs(result or {}) do
        all[#all + 1] = { client = client, info = info }
      end
      pending = pending - 1
      if pending == 0 then
        cb(all)
      end
    end)
  end
end

--- Symbols from workspace/symbol whose name and container match "Type.Member", "Ns.Type.Member" or a bare name,
--- those only a source generator declares included (references can be asked at them).
local function matching_workspace_symbols(symbol, cb)
  local wanted = M.segments(symbol)
  if #wanted == 0 then
    cb(nil)
    return
  end
  local name = wanted[#wanted]
  local container = vim.list_slice(wanted, 1, #wanted - 1)
  workspace_symbols(name, function(all)
    if all == nil then
      cb(nil)
      return
    end
    local out = {}
    for _, e in ipairs(all) do
      local info = e.info
      if M.clean_name(info.name) == name then
        local ok = true
        if #container > 0 then
          local have = M.container_segments(info.containerName)
          ok = ends_with(have, container) or (#have > 0 and ends_with(container, have))
        end
        if ok and info.location then
          out[#out + 1] = e
        end
      end
    end
    cb(out)
  end)
end

--- `cb(sites | nil)`: where "Type.Member" or a bare name is used, declarations left out.
function M.find_references(symbol, max_sites, cb)
  max_sites = tonumber(max_sites) or 100
  matching_workspace_symbols(symbol, function(matches)
    if not matches or #matches == 0 then
      cb(nil)
      return
    end
    local name = M.segments(symbol)
    name = name[#name]
    local targets = {}
    for _, m in ipairs(matches) do
      local loc = m.info.location
      if loc.range then
        targets[#targets + 1] = {
          client = m.client,
          uri = loc.uri,
          position = name_position(loc.uri, loc.range, name, encoding(m.client)),
        }
      end
    end
    if #targets == 0 then
      cb(nil)
      return
    end
    references_for(targets, max_sites, cb)
  end)
end

--- `cb(sites | nil)`: references to the symbol declared in `path` (every overload), declarations left out.
function M.find_references_in_file(path, symbol_path, max_sites, cb)
  max_sites = tonumber(max_sites) or 100
  local wanted = M.segments(symbol_path)
  raw_symbols(path, function(result, buf, client)
    if type(result) ~= "table" or not buf or #wanted == 0 then
      cb(nil)
      return
    end
    -- The references come from a server that offers them: the symbols' own when it does, else another one attached
    -- (with none, the symbols' server is asked anyway, and a failure answers null).
    local refs_clients = clients_for(buf, "textDocument/references")
    local refs_client = refs_clients[1] or client
    for _, c in ipairs(refs_clients) do
      if c.id == client.id then
        refs_client = c
        break
      end
    end
    local uri = vim.uri_from_bufnr(buf)
    local targets = {}
    if #result > 0 and result[1].location ~= nil then
      -- SymbolInformation: nest by ranges for the paths (columns stay in the client's encoding: no lines given).
      local tree = M.convert_symbols(result, nil, "utf-16")
      for _, f in ipairs(M.find_in_tree(tree, wanted)) do
        targets[#targets + 1] = { client = refs_client, uri = uri,
          position = name_position(uri, f.sym.range, wanted[#wanted], encoding(refs_client)) }
      end
    else
      for _, f in ipairs(M.find_in_tree(result, wanted)) do
        local r = f.sym.selectionRange or f.sym.range
        -- Another server's columns may count in another encoding: the name is found again on the line instead.
        local position = refs_client.id == client.id and r.start
          or name_position(uri, r, wanted[#wanted], encoding(refs_client))
        targets[#targets + 1] = { client = refs_client, uri = uri, position = position }
      end
    end
    if #targets == 0 then
      cb(nil)
      return
    end
    references_for(targets, max_sites, cb)
  end)
end

--- `cb(paths | nil)`: the files that declare a type or member of this name.
function M.find_declaration_files(name, cb)
  matching_workspace_symbols(name, function(matches)
    if not matches or #matches == 0 then
      cb(nil)
      return
    end
    local out, seen = {}, {}
    for _, m in ipairs(matches) do
      if is_file_uri(m.info.location.uri) then
        local fname = vim.uri_to_fname(m.info.location.uri)
        local key = paths.key(fname)
        if not seen[key] then
          seen[key] = true
          out[#out + 1] = paths.to_wire(fname)
        end
      end
    end
    cb(#out > 0 and out or nil)
  end)
end

--- Loaded file buffers with no client for documentSymbol or references (for :checkhealth).
function M.buffers_without_server()
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and paths.is_file_buffer(buf) then
      local sym = #clients_for(buf, "textDocument/documentSymbol") > 0
      local refs = #clients_for(buf, "textDocument/references") > 0
      if not sym or not refs then
        out[#out + 1] = { buf = buf, name = vim.api.nvim_buf_get_name(buf), symbols = sym, references = refs }
      end
    end
  end
  return out
end

return M
