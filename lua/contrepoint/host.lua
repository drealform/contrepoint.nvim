-- The editor/* request handlers: each answers one editor-protocol request from the app.
local rpc = require("contrepoint.rpc")
local paths = require("contrepoint.paths")
local text = require("contrepoint.text")
local events = require("contrepoint.events")
local highlight = require("contrepoint.highlight")
local diagnostics = require("contrepoint.diagnostics")
local ui = require("contrepoint.ui")
local trash = require("contrepoint.trash")
local focus = require("contrepoint.focus")
local lsp = require("contrepoint.lsp")
local state = require("contrepoint.state")
local log = require("contrepoint.log")

local M = {}

M.PLUGIN_VERSION = "0.1.6"
M.PROTOCOL_VERSION = 1

-- VS Code's language ids where Neovim's filetype differs.
local language_ids = {
  cs = "csharp",
  sh = "shellscript",
  bash = "shellscript",
  zsh = "shellscript",
  text = "plaintext",
  [""] = "plaintext",
  objc = "objective-c",
  objcpp = "objective-cpp",
  tex = "latex",
  make = "makefile",
  gitcommit = "git-commit",
  gitrebase = "git-rebase",
  jsonc = "jsonc",
  cmake = "cmake",
  dosbatch = "bat",
  ps1 = "powershell",
  vb = "vb",
  fsharp = "fsharp",
  razor = "razor",
  sln = "sln",
}

function M.language_id(buf)
  local ft = vim.bo[buf].filetype or ""
  return language_ids[ft] or ft
end

-- ---------------------------------------------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------------------------------------------

local function need_string(params, key)
  local v = params[key]
  if type(v) ~= "string" or v == "" then
    error(rpc.invalid_params(key .. " must be a non-empty string"))
  end
  return v
end

--- A path that reaches an Ex command (:drop, :edit, :cd): a control character (a line break) in it would end the
--- command and start another, so it is refused here, whatever the app checked.
local function need_path(params, key)
  local v = need_string(params, key)
  if v:find("%c") then
    error(rpc.invalid_params(key .. " must not contain control characters"))
  end
  -- `term://...` opens a terminal (a command) and `+cmd` runs an Ex command, even in table form; blanks before either
  -- change nothing.
  if v:match("^%s*%a[%w+.-]*://") then
    error(rpc.invalid_params(key .. " must be a file path, not a URI"))
  end
  if v:match("^%s*%+") then
    error(rpc.invalid_params(key .. " must not start with +"))
  end
  return v
end

local function need_range(params, key)
  local r = params[key]
  local function pos_ok(p)
    return type(p) == "table" and type(p.line) == "number" and type(p.character) == "number"
  end
  if type(r) ~= "table" or not pos_ok(r.start) or not pos_ok(r["end"]) then
    error(rpc.invalid_params(key .. " must be a range"))
  end
  return r
end

local function opt_version(params, key)
  local v = params[key]
  if v == nil then
    return nil
  end
  if type(v) ~= "number" then
    error(rpc.invalid_params(key .. " must be a number"))
  end
  return v
end

local function null_or(v)
  if v == nil then
    return vim.NIL
  end
  return v
end

function M.document(buf)
  return {
    filePath = paths.of_buffer(buf),
    text = text.doc_text(buf),
    version = vim.api.nvim_buf_get_changedtick(buf),
    languageId = M.language_id(buf),
    isDirty = vim.bo[buf].modified,
  }
end

--- The workspace the app has: the project announced in the hello (it stays until a reconnect), else the project now.
function M.workspace()
  local project = state.project or require("contrepoint.workspace").resolve()
  if not project then
    error(rpc.invalid_params("no project folder: :cd into your project"))
  end
  return require("contrepoint.workspace").to_workspace(project)
end

function M.title_marker(workspace)
  workspace = workspace or M.workspace()
  return "[Contrepoint:" .. (workspace.name or "") .. "]"
end

--- Opens the file in the current window by :drop's rule, without :drop: it takes a file list, which Neovim expands (a
--- backtick in the name would run a shell command) and makes the argument list. The window is split first when its
--- buffer cannot be left (changed, not hidden, in no other window).
local function open_here(abs)
  local cur = vim.api.nvim_get_current_buf()
  local stuck = vim.bo[cur].modified and not vim.o.hidden and vim.bo[cur].bufhidden ~= "hide"
    and #vim.fn.win_findbuf(cur) <= 1
  require("contrepoint.open").edit(stuck and "split" or "edit", abs)
end

--- Shows the file without leaving the current window, a terminal that keeps the keyboard; returns its buffer and window.
--- INVARIANT: the current window never changes, not even for a moment that ends Terminal mode: nvim_win_call only.
local function show_beside(path)
  local abs = paths.normalize(path)
  local buf = paths.find_buffer(abs, false)
  if buf then
    local win
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_buf(w) == buf then
        win = w
        break
      end
    end
    win = win or vim.fn.win_findbuf(buf)[1]
    if win then
      return buf, win
    end
  end
  local code = events.file_window()
  local win
  vim.api.nvim_win_call(code or vim.api.nvim_get_current_win(), function()
    if code then
      open_here(abs)
    else
      require("contrepoint.open").edit("vsplit", abs, "leftabove")
    end
    buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  end)
  return buf, win
end

--- Whether a request leaves the keyboard where it is: a direct apply asks it, and the user is in a terminal (the app's).
local function keeps_focus(params)
  return params.keepFocus == true and vim.bo[vim.api.nvim_get_current_buf()].buftype == "terminal"
end

--- Makes a window on the file current: an existing one in this tab page, else the file window, else :drop's rule.
local function show(path)
  local abs = paths.normalize(path)
  local buf = paths.find_buffer(abs, false)
  if buf then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_buf(win) == buf then
        vim.api.nvim_set_current_win(win)
        return buf
      end
    end
    -- In another tab page: that window, as :drop does.
    local elsewhere = vim.fn.win_findbuf(buf)[1]
    if elsewhere then
      vim.api.nvim_set_current_win(elsewhere)
      return buf
    end
  end
  local win = events.file_window()
  if win and win ~= vim.api.nvim_get_current_win() then
    vim.api.nvim_set_current_win(win)
  end
  open_here(abs)
  return vim.api.nvim_get_current_buf()
end

local function visual_selection(win)
  if win ~= vim.api.nvim_get_current_win() then
    return nil
  end
  -- Blockwise Visual mode (CTRL-V) is a rectangle, not one span of text: taken as one, a replace would overwrite
  -- the text between its rows too. It counts as no selection.
  local mode = vim.fn.mode()
  if mode ~= "v" and mode ~= "V" then
    return nil
  end
  local a = vim.fn.getpos("v")
  local b = vim.fn.getpos(".")
  local sr, sc, er, ec = a[2] - 1, a[3] - 1, b[2] - 1, b[3] - 1
  if sr > er or (sr == er and sc > ec) then
    sr, sc, er, ec = er, ec, sr, sc
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local lines = vim.api.nvim_buf_get_lines(buf, sr, er + 1, false)
  if mode == "V" then
    -- whole lines, the last line ending included
    local n = vim.api.nvim_buf_line_count(buf)
    if er + 1 < n then
      return { sr = sr, sc = 0, er = er + 1, ec = 0, mode = mode }
    end
    return { sr = sr, sc = 0, er = er, ec = #(lines[#lines] or ""), mode = mode }
  end
  -- 'selection' exclusive: the character at the end is not selected.
  if vim.o.selection == "exclusive" then
    return { sr = sr, sc = sc, er = er, ec = math.min(ec, #(lines[#lines] or "")), mode = mode }
  end
  -- inclusive end: take the whole last character
  local last = lines[#lines] or ""
  local ch = vim.fn.strpart(last, ec, 1, true)
  local end_col = math.min(ec + math.max(#ch, 1), #last)
  return { sr = sr, sc = sc, er = er, ec = end_col, mode = mode }
end

local function exit_visual()
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    vim.cmd("normal! \27")
  end
end

-- ---------------------------------------------------------------------------------------------------------------
-- Handlers
-- ---------------------------------------------------------------------------------------------------------------

local H = {}
M.handlers = H

--- The keys the app names in its hints (config `keys`): only non-empty strings, nil when none is left.
function M.hint_keys()
  local keys = require("contrepoint.config").options.keys
  if type(keys) ~= "table" then
    return nil
  end
  local out = {}
  for _, name in ipairs({ "paste", "save", "delete" }) do
    if type(keys[name]) == "string" and keys[name] ~= "" then
      out[name] = keys[name]
    end
  end
  return next(out) and out or nil
end

--- What to tell the user when the app speaks another editor protocol than this plugin, saying which side to update;
--- nil when they match (or the app does not say).
function M.protocol_mismatch(app_protocol, app_version)
  if type(app_protocol) ~= "number" or app_protocol == M.PROTOCOL_VERSION then
    return nil
  end
  local app = "The Contrepoint app" .. (type(app_version) == "string" and (" " .. app_version) or "")
  if app_protocol > M.PROTOCOL_VERSION then
    return string.format("%s speaks editor protocol %d, newer than this plugin's %d: update the plugin "
      .. "(:Lazy update, or your plugin manager's update). Some features may fail until then.", app, app_protocol, M.PROTOCOL_VERSION)
  end
  return string.format("%s speaks editor protocol %d, older than this plugin's %d: run :Contrepoint install to "
    .. "update the app, then restart it. Some features may fail until then.", app, app_protocol, M.PROTOCOL_VERSION)
end

H["editor/hello"] = function(params, _, conn)
  state.app = { appVersion = params.appVersion, protocolVersion = params.protocolVersion, appPid = params.appPid }
  local mismatch = M.protocol_mismatch(params.protocolVersion, params.appVersion)
  if mismatch then
    log.warn(mismatch)
  end
  local workspace = require("contrepoint.workspace")
  local project, why = workspace.resolve()
  if not project then
    -- :cd away from the project between the connect and the hello: the app gets no workspace, and is told why.
    require("contrepoint.notice").show("Contrepoint: " .. why, vim.log.levels.WARN)
    error(rpc.invalid_params(why))
  end
  state.project = project
  if project.source == "language server" or project.source == "project marker" then
    log.info("Project %s, from the open file's %s (Neovim is in %s)", project.root, project.source, workspace.current_dir())
    require("contrepoint.notice").show("Contrepoint: project " .. project.root .. " (from the open file)", vim.log.levels.INFO)
  end
  local ws = workspace.to_workspace(project)
  local v = vim.version()
  local marker = M.title_marker(ws)
  local reason = state.reason or "startup"
  state.reason = "startup"
  local answer = {
    protocolVersion = M.PROTOCOL_VERSION,
    hostKind = "neovim",
    hostName = "Neovim",
    hostVersion = string.format("%d.%d.%d", v.major, v.minor, v.patch),
    pluginVersion = M.PLUGIN_VERSION,
    pid = vim.uv.os_getpid(),
    workspace = ws,
    capabilities = {
      decorations = true,
      diffView = true,
      reliableSaveSignal = true,
      problemsPush = true,
      diagnosticsForUnopenedFiles = false,
      windowReload = false,
      clipboardPaste = true,
      choose = true,
      openFolder = true,
      closeDocument = true,
      restartLanguageServer = diagnostics.can_restart_servers(),
    },
    reveal = true,
    reason = reason,
    titleMarker = marker,
    keys = M.hint_keys(),
  }
  vim.schedule(function()
    -- Closed or replaced before this ran: the session the hello started is gone, and what waits for a hello waits for
    -- the next one.
    if conn and (state.conn ~= conn or conn.closed) then
      return
    end
    state.hello_done = true
    focus.set_title(marker)
    local queued = state.after_hello
    state.after_hello = {}
    for _, fn in ipairs(queued) do
      pcall(fn)
    end
  end)
  return answer
end

H["editor/getWorkspace"] = function()
  return M.workspace()
end

H["editor/getOpenDocument"] = function(params)
  local buf = paths.find_buffer(need_string(params, "filePath"), true)
  return buf and M.document(buf) or vim.NIL
end

H["editor/isOpen"] = function(params)
  local buf = paths.find_buffer(need_string(params, "filePath"), true)
  return buf ~= nil and #vim.fn.win_findbuf(buf) > 0
end

H["editor/getActiveEditor"] = function()
  local win = events.file_window()
  if not win then
    return vim.NIL
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local cursor = vim.api.nvim_win_get_cursor(win)
  local row, col = cursor[1] - 1, cursor[2]
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local selected = ""
  local sel = visual_selection(win)
  if sel then
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    selected = text.text_between(lines, sel.sr, sel.sc, sel.er, sel.ec, text.line_ending(buf))
  end
  return {
    document = M.document(buf),
    cursor = { line = row, character = text.byte_to_utf16(line, col) },
    selectedText = selected,
    lineCount = text.line_count(buf),
  }
end

H["editor/showDocument"] = function(params)
  local path = need_path(params, "filePath")
  local ok, buf = pcall(keeps_focus(params) and show_beside or show, path)
  if not ok then
    error(rpc.error(rpc.INTERNAL_ERROR, "Could not open " .. path .. ": " .. tostring(buf)))
  end
  return M.document(buf)
end

H["editor/select"] = function(params)
  local path = need_path(params, "filePath")
  local range = need_range(params, "range")
  local keep = keeps_focus(params)
  local ok, buf, beside = pcall(keep and show_beside or show, path)
  if not ok then
    error(rpc.error(rpc.INTERNAL_ERROR, "Could not open " .. path .. ": " .. tostring(buf)))
  end
  local win = beside or vim.api.nvim_get_current_win()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local eol = text.final_eol(buf)
  local n = #lines
  local function clamp(p)
    local r, c = text.to_byte_pos(lines, eol, p)
    if not r then
      r = math.max(math.min(p.line, n - 1), 0)
      c = #lines[r + 1]
    end
    if r >= n then
      r, c = n - 1, #lines[n]
    end
    return r, c
  end
  local sr, sc = clamp(range.start)
  if keep then
    -- The cursor only: Visual mode belongs to the current window, which stays the terminal.
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { sr + 1, sc })
      vim.cmd("normal! zz")
    end)
    return vim.NIL
  end
  local er, ec = clamp(range["end"])
  exit_visual()
  if sr == er and sc == ec then
    vim.api.nvim_win_set_cursor(win, { sr + 1, sc })
  else
    -- A character-wise selection whatever the last Visual mode was (`gv` would reuse a line- or block-wise one).
    -- With 'selection' exclusive the cursor goes to the end itself; otherwise the end is inclusive, so the cursor
    -- goes back to the start of the last selected character (a range ending at column 0 ends on the line before).
    if vim.o.selection ~= "exclusive" then
      if ec == 0 and er > sr then
        er = er - 1
        ec = #lines[er + 1]
      end
      local prefix = lines[er + 1]:sub(1, ec)
      local chars = vim.fn.strchars(prefix, 1) -- composing characters go with their base, as byteidx() counts
      ec = chars > 0 and vim.fn.byteidx(prefix, chars - 1) or 0
    end
    vim.api.nvim_win_set_cursor(win, { sr + 1, sc })
    vim.cmd("normal! v")
    vim.api.nvim_win_set_cursor(win, { er + 1, ec })
  end
  vim.cmd("normal! zz")
  return vim.NIL
end

H["editor/getDirtyFiles"] = function()
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and paths.is_file_buffer(buf) and vim.bo[buf].modified then
      out[#out + 1] = paths.of_buffer(buf)
    end
  end
  return out
end

local function write_buffer(buf)
  -- Neovim would ask whether to overwrite a file changed on disk since it was read, and hold the request meanwhile.
  if require("contrepoint.disk").changed(buf) then
    log.warn("Not saved: %s changed on disk since Neovim read it. Reload it (:e) or save it yourself (:w!).",
      vim.api.nvim_buf_get_name(buf))
    return false
  end
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd("silent write")
  end)
  if not ok then
    log.warn("Could not save %s: %s", vim.api.nvim_buf_get_name(buf), tostring(err))
    return false
  end
  return not vim.bo[buf].modified
end

H["editor/saveAll"] = function()
  local all = true
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and paths.is_file_buffer(buf) and vim.bo[buf].modified then
      if not write_buffer(buf) then
        all = false
      end
    end
  end
  return all
end

H["editor/applyEdit"] = function(params)
  local path = need_string(params, "filePath")
  local range = need_range(params, "range")
  if type(params.text) ~= "string" then
    error(rpc.invalid_params("text must be a string"))
  end
  if type(params.expectedVersion) ~= "number" then
    error(rpc.invalid_params("expectedVersion must be a number"))
  end
  local buf = paths.find_buffer(path, true)
  if not buf then
    return vim.NIL
  end
  return null_or(text.apply_edit(buf, range, params.text, params.expectedVersion))
end

H["editor/saveDocument"] = function(params)
  local buf = paths.find_buffer(need_string(params, "filePath"), true)
  local expected = opt_version(params, "expectedVersion")
  if not buf then
    return false
  end
  if expected and vim.api.nvim_buf_get_changedtick(buf) ~= expected then
    return false
  end
  return write_buffer(buf)
end

H["editor/reloadFromDisk"] = function(params)
  local buf = paths.find_buffer(need_string(params, "filePath"), true)
  local expected = opt_version(params, "expectedVersion")
  if not buf then
    return false
  end
  if expected and vim.api.nvim_buf_get_changedtick(buf) ~= expected then
    return false
  end
  local ok, err = pcall(vim.api.nvim_buf_call, buf, function()
    vim.cmd("silent edit!")
  end)
  if not ok then
    log.warn("Could not reload %s: %s", vim.api.nvim_buf_get_name(buf), tostring(err))
    return false
  end
  return true
end

H["editor/replaceSelection"] = function(params)
  if type(params.text) ~= "string" then
    error(rpc.invalid_params("text must be a string"))
  end
  local win = events.file_window()
  if not win then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  if not vim.bo[buf].modifiable then
    return false
  end
  local new = text.split_lines(params.text)
  local sel = visual_selection(win)
  text.break_undo(buf)
  local ok, err = pcall(function()
    if sel then
      exit_visual()
      vim.api.nvim_buf_set_text(buf, sel.sr, sel.sc, sel.er, sel.ec, new)
    else
      -- No selection, or a blockwise one (left as no selection): the text goes in at the cursor, out of Visual mode.
      if win == vim.api.nvim_get_current_win() then
        exit_visual()
      end
      local c = vim.api.nvim_win_get_cursor(win)
      vim.api.nvim_buf_set_text(buf, c[1] - 1, c[2], c[1] - 1, c[2], new)
    end
  end)
  text.break_undo(buf)
  if not ok then
    log.warn("replaceSelection failed: %s", tostring(err))
    return false
  end
  return true
end

H["editor/setHighlight"] = function(params)
  local path = need_string(params, "filePath")
  local range = params.range
  if range ~= nil then
    range = need_range(params, "range")
  end
  local kind = params.kind == "delete" and "delete" or "change"
  local buf = paths.find_buffer(path, true)
  if not buf or range == nil then
    highlight.clear()
  else
    highlight.set(buf, range, kind)
  end
  return vim.NIL
end

H["editor/clearHighlights"] = function()
  highlight.clear()
  return vim.NIL
end

H["editor/setClipboard"] = function(params)
  if type(params.text) ~= "string" then
    error(rpc.invalid_params("text must be a string"))
  end
  -- Registers hold lines split at `\n` only: a `\r` kept from `\r\n` would end up inside each pasted line, and a dos
  -- buffer would then write it as `\r\r\n`. The buffer adds its own line endings; the clipboard tool adds Windows'.
  local lines = text.split_lines(params.text)
  if vim.fn.has("clipboard") == 1 then
    pcall(vim.fn.setreg, "+", lines, "v")
  end
  vim.fn.setreg('"', lines, "v")
  return vim.NIL
end

H["editor/showMessage"] = function(params)
  ui.show_message(params.message, params.isWarning == true)
  return vim.NIL
end

H["editor/confirm"] = function(params, reply)
  ui.confirm(tostring(params.question or ""), params.confirmLabel, params.declineLabel, function(yes)
    reply(yes)
  end)
  return rpc.ASYNC
end

H["editor/choose"] = function(params, reply)
  if type(params.options) ~= "table" or #params.options == 0 then
    error(rpc.invalid_params("options must be a non-empty list"))
  end
  ui.choose(tostring(params.question or ""), params.options, function(index)
    reply(index == nil and vim.NIL or index)
  end)
  return rpc.ASYNC
end

--- Whether a path is absolute: `C:\` or `C:/` or `\\server` on Windows, `/` elsewhere. Not vim.fn.isabsolutepath,
--- which Neovim 0.10 does not have.
local function is_absolute(path)
  if vim.fn.has("win32") == 1 then
    return path:match("^%a:[/\\]") ~= nil or path:match("^[/\\][/\\]") ~= nil
  end
  return path:sub(1, 1) == "/"
end

--- Opens the folder as Neovim's project: a :cd (:tcd when this tab has its own folder), answered first. The
--- DirChanged that follows reconnects for the new project as any :cd does (init._on_dir_changed).
H["editor/openFolder"] = function(params, reply)
  local folder = need_path(params, "path")
  -- Only an absolute path reaches :cd: `:cd -` goes to the previous folder, a relative one depends on the current one.
  if not is_absolute(folder) then
    error(rpc.invalid_params("path must be absolute"))
  end
  if vim.fn.isdirectory(folder) ~= 1 then
    return false
  end
  reply(true)
  vim.schedule(function()
    -- Table form, `%` and `#` literal: nothing in the folder's name is parsed as Ex.
    local cmd = vim.fn.haslocaldir(-1, 0) == 1 and "tcd" or "cd"
    local ok, err = pcall(vim.cmd, { cmd = cmd, args = { folder }, magic = { file = false, bar = false } })
    if not ok then
      log.warn("Could not open %s: %s", folder, tostring(err))
    end
  end)
  return rpc.ASYNC
end

H["editor/moveToTrash"] = function(params, reply)
  trash.move_to_trash(need_string(params, "filePath"), function(ok)
    reply(ok)
  end)
  return rpc.ASYNC
end

--- Closes the file's buffer only when it has no unsaved changes: the modified check and the delete run in this same
--- main-loop step, and the delete is never forced, so nothing is asked, saved or lost.
H["editor/closeDocument"] = function(params)
  local path = need_string(params, "filePath")
  if params.onlyIfUnmodified ~= true then
    error(rpc.invalid_params("onlyIfUnmodified must be true"))
  end
  local buf = paths.find_buffer(path, false)
  if not buf then
    return { closed = false, reason = "notOpen" }
  end
  if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified then
    return { closed = false, reason = "unsaved" }
  end
  local ok, err = pcall(vim.api.nvim_buf_delete, buf, { force = false })
  if not ok then
    log.warn("Could not close %s: %s", path, tostring(err))
    return { closed = false }
  end
  return { closed = true }
end

H["editor/restartLanguageServer"] = function()
  return diagnostics.restart_servers()
end

H["editor/getDocumentSymbols"] = function(params, reply)
  lsp.document_symbols(need_string(params, "filePath"), function(symbols)
    reply(null_or(symbols))
  end)
  return rpc.ASYNC
end

H["editor/findReferences"] = function(params, reply)
  local symbol = need_string(params, "symbol")
  lsp.find_references(symbol, params.maxSites, function(sites)
    reply(null_or(sites))
  end)
  return rpc.ASYNC
end

H["editor/findReferencesInFile"] = function(params, reply)
  local path = need_string(params, "filePath")
  local symbol_path = need_string(params, "symbolPath")
  lsp.find_references_in_file(path, symbol_path, params.maxSites, function(sites)
    reply(null_or(sites))
  end)
  return rpc.ASYNC
end

H["editor/getProblems"] = function()
  return diagnostics.all()
end

H["editor/getFileDiagnostics"] = function(params)
  return diagnostics.answer_for_file(need_string(params, "filePath"))
end

H["editor/findDeclarationFiles"] = function(params, reply)
  lsp.find_declaration_files(need_string(params, "name"), function(files)
    reply(null_or(files))
  end)
  return rpc.ASYNC
end

H["editor/showDiff"] = function(params)
  local left = need_path(params, "leftPath")
  local right = need_path(params, "rightPath")
  local ok, err = pcall(ui.show_diff, left, right, params.title, params.leftLabel, params.rightLabel)
  if not ok then
    error(rpc.error(rpc.INTERNAL_ERROR, "Could not open the diff: " .. tostring(err)))
  end
  return vim.NIL
end

H["editor/watchDocuments"] = function(params)
  local list = params.filePaths
  if list ~= nil and type(list) ~= "table" then
    error(rpc.invalid_params("filePaths must be an array"))
  end
  events.set_watched(list or {})
  return vim.NIL
end

H["editor/reveal"] = function(params, reply)
  focus.reveal(params.deadlineMs, function(ok)
    reply(ok)
  end)
  return rpc.ASYNC
end

--- The app's notifications. `editor/detached`: the app's Hands client left this session (the connection stays):
--- what it showed or watched here is dropped, as a close would, rather than left behind for no one.
M.notifications = {
  ["editor/detached"] = function()
    highlight.clear()
    events.set_watched({})
  end,
  -- The user saved the armed change: the terminal front end cannot come forward itself, the apps can.
  ["editor/showApp"] = function()
    require("contrepoint.launcher").show_terminal()
  end,
}

--- Every method this plugin answers (for tests and :checkhealth).
function M.methods()
  local out = vim.tbl_keys(H)
  table.sort(out)
  return out
end

return M
