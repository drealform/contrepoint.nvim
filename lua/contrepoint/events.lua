-- Editor events reported to the app: the active file, buffer changes (in full for watched files), saves, closes and
-- diagnostics changes.
local paths = require("contrepoint.paths")
local state = require("contrepoint.state")
local text = require("contrepoint.text")
local log = require("contrepoint.log")

local M = {}

M.DEBOUNCE_MS = 300

M.enabled = false
M.gen = 0 -- attachments from an older generation detach themselves
M.watched = {} ---@type table<string, boolean> path keys
M.attached = {} ---@type table<integer, integer> buf -> generation
M.shadow = {} ---@type table<integer, string[]> watched buffers' lines as last sent (or since watched)
M.pending_changed = {} ---@type table<integer, boolean>
M.last_active = nil
M.last_file_win = nil
M.closed_sent = {}

local group = nil
local timers = {}

local function debounce(name, fn)
  if timers[name] then
    return
  end
  local timer = vim.uv.new_timer()
  timers[name] = timer
  timer:start(M.DEBOUNCE_MS, 0, function()
    vim.schedule(function()
      -- Stopped (disable) after it fired, and maybe replaced since: a newer timer under the same name is not this one's
      -- to clear, and a stopped one's call is dropped.
      if timers[name] ~= timer then
        return
      end
      timers[name] = nil
      if not timer:is_closing() then
        timer:close()
      end
      fn()
    end)
  end)
end

local function stop_timers()
  for name, t in pairs(timers) do
    if not t:is_closing() then
      t:stop()
      t:close()
    end
    timers[name] = nil
  end
end

local function is_watched(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= "" and M.watched[paths.key(name)] == true
end

--- True when the buffer is empty, without failing inside a change callback.
local function safe_empty(buf, lines)
  if #lines ~= 1 or lines[1] ~= "" then
    return false
  end
  local ok, empty = pcall(text.is_empty, buf)
  return ok and empty
end

local function doc_text(buf, lines)
  if safe_empty(buf, lines) then
    return ""
  end
  local le = text.line_ending(buf)
  local bo = vim.bo[buf]
  local eol = bo.eol
  if not bo.binary and bo.fixeol then
    eol = true
  end
  return table.concat(lines, le) .. (eol and le or "")
end
M.doc_text = doc_text

local function flush_changed()
  local pending = M.pending_changed
  M.pending_changed = {}
  for buf in pairs(pending) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) and paths.is_file_buffer(buf) then
      state.notify("editor/documentChanged", {
        filePath = paths.of_buffer(buf),
        version = vim.api.nvim_buf_get_changedtick(buf),
      })
    end
  end
end

--- Bytes of a buffer given as lines, as Neovim counts them for on_bytes (every line followed by a newline).
local function byte_length(lines)
  local n = 0
  for _, l in ipairs(lines) do
    n = n + #l + 1
  end
  return n
end

--- The 0-based row and byte column of a byte offset in `lines` (each line followed by a newline).
local function position_of(lines, offset)
  for i, l in ipairs(lines) do
    if offset <= #l then
      return i - 1, offset
    end
    offset = offset - #l - 1
  end
  return #lines, 0
end

-- The changes of a watched buffer between two sends are merged into one edit: Neovim reports a visual-mode `p` as a
-- delete and then an insert, and the app must see the paste as one replacement, as other editors report it. A batch
-- keeps the lines before its first change and how many bytes no change of it touched at either end; the edit sent is
-- everything between them, so it is as wide as the changes (a paste stays whole, never trimmed to a smaller diff).
-- `len` is the buffer's byte length after the batch's changes so far, kept from the byte counts Neovim reports, so a
-- change costs the same in a large file as in a small one: the buffer is read once per send (flush_queue), not once
-- per change (a :%s over a large file makes one change per line).
M.batch = {} ---@type table<integer, { old: string[], head: integer, tail: integer, len: integer }>
local flush_scheduled = false

local function on_bytes(_, buf, _, _, _, start_byte, _, _, old_bytes, _, _, new_bytes)
  if not M.enabled or M.attached[buf] == nil then
    return true
  end
  if not paths.is_file_buffer(buf) then
    return
  end
  if not is_watched(buf) then
    M.pending_changed[buf] = true
    debounce("changed", flush_changed)
    return
  end
  local batch = M.batch[buf]
  if not batch then
    local old = M.shadow[buf]
    local len
    if old then
      len = byte_length(old)
    else
      -- Not followed since it was last sent (not expected for a watched buffer): its text now, the change already in.
      old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      len = byte_length(old) - new_bytes + old_bytes
    end
    batch = { old = old, head = math.huge, tail = math.huge, len = len }
    M.batch[buf] = batch
  end
  batch.head = math.min(batch.head, start_byte)
  -- batch.len is the length before this change: the bytes after the changed part are untouched at the end.
  batch.tail = math.min(batch.tail, math.max(batch.len - start_byte - old_bytes, 0))
  batch.len = batch.len - old_bytes + new_bytes
  if not flush_scheduled then
    flush_scheduled = true
    vim.schedule(M.flush_queue)
  end
end

--- True when `head` bytes at the start and `tail` at the end are the same in both texts (each line plus a newline).
local function ends_unchanged(old_lines, new_lines, head, tail)
  local old_s = table.concat(old_lines, "\n") .. "\n"
  local new_s = table.concat(new_lines, "\n") .. "\n"
  return old_s:sub(1, head) == new_s:sub(1, head)
    and (tail == 0 or old_s:sub(#old_s - tail + 1) == new_s:sub(#new_s - tail + 1))
end

--- The batch's one edit, in the text before it: from the first byte any change touched to the last.
function M.batch_edit(buf, batch, new_lines)
  local old_lines = batch.old
  local old_len, new_len = byte_length(old_lines), byte_length(new_lines)
  local head = math.min(batch.head, old_len, new_len)
  local tail = math.min(batch.tail, old_len - head, new_len - head)
  -- The ends come from Neovim's byte counts, not from the text (on_bytes reads no text). Where the counts and the
  -- text disagree (an emptied buffer is one line, yet reported as 0 bytes), the whole text is the edit: always right.
  if not ends_unchanged(old_lines, new_lines, head, tail) then
    log.debug("A change's byte counts did not match the text; sending the whole text as the edit")
    head, tail = 0, 0
  end
  local sr, sc = position_of(old_lines, head)
  local er, ec = position_of(old_lines, old_len - tail)
  local nsr, nsc = position_of(new_lines, head)
  local ner, nec = position_of(new_lines, new_len - tail)
  return {
    range = { start = text.to_utf16_pos(old_lines, sr, sc), ["end"] = text.to_utf16_pos(old_lines, er, ec) },
    text = text.text_between(new_lines, nsr, nsc, ner, nec, text.line_ending(buf)),
  }
end

--- Sends each watched buffer's batch, from the main loop once the changes of the moment are done, with the buffer's
--- version then (b:changedtick may still grow after the last callback: Neovim counts the 'modified' flag too).
function M.flush_queue()
  flush_scheduled = false
  local batches = M.batch
  M.batch = {}
  for buf, batch in pairs(batches) do
    -- Not for a buffer unloaded or closed meanwhile: editor/documentClosed may have gone out already.
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_is_loaded(buf) and not M.closed_sent[buf] then
      local new_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      M.shadow[buf] = new_lines
      state.notify("editor/documentChanged", {
        filePath = paths.of_buffer(buf),
        version = vim.api.nvim_buf_get_changedtick(buf),
        edits = { M.batch_edit(buf, batch, new_lines) },
        text = doc_text(buf, new_lines),
      })
    end
  end
end

local function on_reload(_, buf)
  -- The reload sends the whole new text, replacing the text the app has: a batch not sent yet is dropped with it.
  local pending = M.batch[buf]
  if pending then
    M.batch[buf] = nil
    M.shadow[buf] = pending.old
  end
  vim.schedule(function()
    if not M.enabled or not vim.api.nvim_buf_is_valid(buf) or not paths.is_file_buffer(buf) then
      return
    end
    if not is_watched(buf) then
      M.pending_changed[buf] = true
      debounce("changed", flush_changed)
      return
    end
    local old = M.shadow[buf] or {}
    local new_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local end_pos = #old > 0 and { line = #old, character = 0 } or { line = 0, character = 0 }
    if not text.final_eol(buf) and #old > 0 then
      end_pos = text.to_utf16_pos(old, #old - 1, #old[#old])
    end
    M.shadow[buf] = new_lines
    local new_text = doc_text(buf, new_lines)
    state.notify("editor/documentChanged", {
      filePath = paths.of_buffer(buf),
      version = vim.api.nvim_buf_get_changedtick(buf),
      edits = { { range = { start = { line = 0, character = 0 }, ["end"] = end_pos }, text = new_text } },
      text = new_text,
    })
  end)
end

local function on_detach(_, buf)
  M.attached[buf] = nil
  M.shadow[buf] = nil
  M.batch[buf] = nil
end

--- Follows a file buffer's changes (once per generation).
function M.attach(buf)
  if not M.enabled or not vim.api.nvim_buf_is_loaded(buf) or not paths.is_file_buffer(buf) then
    return
  end
  if M.attached[buf] == M.gen then
    return
  end
  local gen = M.gen
  local ok = vim.api.nvim_buf_attach(buf, false, {
    on_bytes = function(...)
      if M.attached[buf] ~= gen then
        return true
      end
      local cok, detach = pcall(on_bytes, ...)
      if not cok then
        log.error("change event failed: %s", tostring(detach))
        return
      end
      return detach
    end,
    on_reload = function(...)
      if M.attached[buf] == gen then
        on_reload(...)
      end
    end,
    on_detach = function(...)
      if M.attached[buf] == gen then
        on_detach(...)
      end
    end,
  })
  if ok then
    M.attached[buf] = gen
    if is_watched(buf) then
      M.shadow[buf] = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    end
  end
end

--- Replaces the set of files whose changes are reported in full.
function M.set_watched(file_paths)
  M.watched = {}
  for _, p in ipairs(file_paths or {}) do
    if type(p) == "string" and p ~= "" then
      M.watched[paths.key(p)] = true
    end
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and paths.is_file_buffer(buf) then
      if is_watched(buf) then
        M.shadow[buf] = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        M.attach(buf)
      else
        M.shadow[buf] = nil
        M.batch[buf] = nil -- no longer watched: its pending edit is not sent
      end
    end
  end
end

local function on_enter(buf)
  if not paths.is_file_buffer(buf) then
    return
  end
  M.last_file_win = vim.api.nvim_get_current_win()
  if M.last_active == buf then
    return
  end
  M.last_active = buf
  state.notify("editor/activeDocumentChanged", {
    filePath = paths.of_buffer(buf),
    version = vim.api.nvim_buf_get_changedtick(buf),
  })
end

local function on_closed(buf)
  if not paths.is_file_buffer(buf) or M.closed_sent[buf] then
    return
  end
  M.closed_sent[buf] = true
  M.shadow[buf] = nil
  M.batch[buf] = nil
  M.pending_changed[buf] = nil
  if M.last_active == buf then
    M.last_active = nil
  end
  state.notify("editor/documentClosed", { filePath = paths.of_buffer(buf) })
end

--- Starts reporting events (on connect).
function M.enable()
  if M.enabled then
    return
  end
  M.enabled = true
  M.gen = M.gen + 1
  M.last_active = nil
  group = vim.api.nvim_create_augroup("contrepoint_events", { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = function(ev)
      on_enter(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufFilePost", "BufAdd" }, {
    group = group,
    callback = function(ev)
      M.closed_sent[ev.buf] = nil
      M.attach(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(ev)
      local buf = ev.buf
      if not paths.is_file_buffer(buf) then
        return
      end
      M.attach(buf)
      state.notify("editor/documentSaved", { filePath = paths.of_buffer(buf), text = text.doc_text(buf) })
    end,
  })
  vim.api.nvim_create_autocmd({ "BufUnload", "BufDelete", "BufWipeout" }, {
    group = group,
    callback = function(ev)
      on_closed(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("DiagnosticChanged", {
    group = group,
    callback = function()
      debounce("problems", function()
        state.notify("editor/problemsChanged")
      end)
    end,
  })
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    M.attach(buf)
  end
  local cur = vim.api.nvim_get_current_buf()
  if paths.is_file_buffer(cur) then
    M.last_file_win = vim.api.nvim_get_current_win()
    M.last_active = cur
  end
end

--- Stops reporting (on disconnect); attachments detach at their next change.
function M.disable()
  if not M.enabled then
    return
  end
  M.enabled = false
  M.gen = M.gen + 1
  M.attached = {}
  M.shadow = {}
  M.pending_changed = {}
  M.watched = {}
  M.batch = {}
  -- A buffer closed while disconnected is not reported, so a close remembered from this session would only hide the
  -- same buffer's close in the next.
  M.closed_sent = {}
  stop_timers()
  if group then
    pcall(vim.api.nvim_del_augroup_by_id, group)
    group = nil
  end
end

--- The window the user last worked in on a file (the current one when it holds a file).
function M.file_window()
  local cur = vim.api.nvim_get_current_win()
  if paths.is_file_buffer(vim.api.nvim_win_get_buf(cur)) then
    return cur
  end
  local w = M.last_file_win
  if w and vim.api.nvim_win_is_valid(w) and paths.is_file_buffer(vim.api.nvim_win_get_buf(w)) then
    return w
  end
  return nil
end

return M
