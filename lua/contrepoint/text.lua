-- Document text, positions and edits as the protocol defines them: 0-based lines, UTF-16 columns, the buffer's text
-- as the file would be written, and a line count that includes the empty line after a final line ending.
local M = {}

local function char_len(c)
  if c < 0x80 then
    return 1
  elseif c < 0xC0 then
    return 1 -- a stray continuation byte counts as one unit
  elseif c < 0xE0 then
    return 2
  elseif c < 0xF0 then
    return 3
  end
  return 4
end

--- UTF-16 code units in the first `col` bytes of `line` (a character cut by `col` is not counted).
function M.byte_to_utf16(line, col)
  local n = math.min(col, #line)
  local units, i = 0, 1
  while i <= n do
    local len = char_len(line:byte(i))
    if i + len - 1 > n then
      break
    end
    units = units + (len == 4 and 2 or 1)
    i = i + len
  end
  return units
end

--- Byte offset of UTF-16 column `units` in `line`, clamped to the line's length (a column inside a surrogate pair
--- rounds down to the character's start).
function M.utf16_to_byte(line, units)
  local u, i, n = 0, 1, #line
  while i <= n and u < units do
    local len = math.min(char_len(line:byte(i)), n - i + 1)
    local w = len == 4 and 2 or 1
    if u + w > units then
      break
    end
    u = u + w
    i = i + len
  end
  return i - 1
end

function M.utf16_len(line)
  return M.byte_to_utf16(line, #line)
end

--- Splits text sent by the app into lines; `\r\n`, `\n` and a lone `\r` (old Mac) each end a line.
function M.split_lines(s)
  s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
  return vim.split(s, "\n", { plain = true })
end

--- True when the buffer holds no text at all (not even one empty line that would be written as "\n").
function M.is_empty(buf)
  if vim.api.nvim_buf_line_count(buf) ~= 1 then
    return false
  end
  if vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] ~= "" then
    return false
  end
  local size = vim.api.nvim_buf_call(buf, function()
    return vim.fn.line2byte(vim.fn.line("$") + 1)
  end)
  return size == -1
end

--- True when writing the buffer would end the file with a line ending.
function M.final_eol(buf)
  if M.is_empty(buf) then
    return false
  end
  local bo = vim.bo[buf]
  if bo.binary or not bo.fixeol then
    return bo.eol
  end
  return true
end

function M.line_ending(buf)
  local ff = vim.bo[buf].fileformat
  if ff == "dos" then
    return "\r\n"
  elseif ff == "mac" then
    return "\r"
  end
  return "\n"
end

--- The buffer as the file would be written.
function M.doc_text(buf, lines)
  if M.is_empty(buf) then
    return ""
  end
  lines = lines or vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local le = M.line_ending(buf)
  return table.concat(lines, le) .. (M.final_eol(buf) and le or "")
end

--- Lines as the protocol counts them: "a\n" has 2.
function M.line_count(buf)
  if M.is_empty(buf) then
    return 1
  end
  return vim.api.nvim_buf_line_count(buf) + (M.final_eol(buf) and 1 or 0)
end

--- Byte position (0-based row, byte column) of a protocol position, or nil when it lies outside the document.
--- The empty line after a final line ending is row #lines, column 0.
function M.to_byte_pos(lines, has_final_eol, pos)
  if type(pos) ~= "table" or type(pos.line) ~= "number" or type(pos.character) ~= "number" then
    return nil
  end
  local row = pos.line
  if row < 0 or pos.character < 0 then
    return nil
  end
  if row < #lines then
    return row, M.utf16_to_byte(lines[row + 1], pos.character)
  end
  if row == #lines and has_final_eol then
    return row, 0
  end
  return nil
end

--- Protocol position of a byte position in `lines` (row may be #lines: the line after a final line ending).
function M.to_utf16_pos(lines, row, col)
  local line = lines[row + 1] or ""
  return { line = row, character = M.byte_to_utf16(line, col) }
end

--- Starts a new undo block in `buf`, so the next change is one undo step of its own.
function M.break_undo(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("let &l:undolevels = &l:undolevels")
  end)
end

local function set_no_final_eol(buf)
  vim.bo[buf].eol = false
  vim.bo[buf].fixeol = false
end

--- Replaces `range` with `text` as one undo step, only while b:changedtick is `expected`. Returns the new
--- changedtick, or nil when the version moved on, the range is outside the document, or the buffer refused the edit.
function M.apply_edit(buf, range, text, expected)
  if type(range) ~= "table" or type(text) ~= "string" then
    return nil
  end
  if vim.api.nvim_buf_get_changedtick(buf) ~= expected then
    return nil
  end
  if not vim.bo[buf].modifiable then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local empty = M.is_empty(buf)
  local eol = not empty and M.final_eol(buf)
  local sr, sc = M.to_byte_pos(lines, eol, range.start)
  local er, ec = M.to_byte_pos(lines, eol, range["end"])
  if not sr or not er or sr > er or (sr == er and sc > ec) then
    return nil
  end
  local new = M.split_lines(text)
  local n = #lines

  M.break_undo(buf)
  local ok, err = pcall(function()
    if empty then
      -- The whole document is "": the result is the inserted text.
      if text == "" then
        return
      end
      if #new > 1 and new[#new] == "" then
        table.remove(new)
        vim.api.nvim_buf_set_lines(buf, 0, -1, true, new)
        -- The text ends with a line ending: written without 'fixeol' the buffer's own 'eol' decides, and an empty
        -- file read with 'nofixeol' has it off.
        vim.bo[buf].eol = true
      else
        vim.api.nvim_buf_set_lines(buf, 0, -1, true, new)
        set_no_final_eol(buf)
      end
    elseif er == n then
      -- The range ends on the empty line after the final line ending.
      local ends_with_eol = #new > 1 and new[#new] == ""
      if ends_with_eol then
        table.remove(new)
      end
      if sr == n then
        if ends_with_eol then
          vim.api.nvim_buf_set_lines(buf, n, n, true, new)
        elseif text ~= "" then
          vim.api.nvim_buf_set_lines(buf, n, n, true, new)
          set_no_final_eol(buf)
        end
      else
        vim.api.nvim_buf_set_text(buf, sr, sc, n - 1, #lines[n], new)
        if not ends_with_eol then
          set_no_final_eol(buf)
        end
      end
    else
      vim.api.nvim_buf_set_text(buf, sr, sc, er, ec, new)
    end
  end)
  M.break_undo(buf)
  if not ok then
    require("contrepoint.log").warn("applyEdit failed: %s", tostring(err))
    return nil
  end
  return vim.api.nvim_buf_get_changedtick(buf)
end

--- Text between two byte positions of `lines` (rows may be #lines), lines joined with `le`.
function M.text_between(lines, sr, sc, er, ec, le)
  local function get(r)
    return lines[r + 1] or ""
  end
  if sr == er then
    return get(sr):sub(sc + 1, ec)
  end
  local parts = { get(sr):sub(sc + 1) }
  for r = sr + 1, er - 1 do
    parts[#parts + 1] = get(r)
  end
  parts[#parts + 1] = get(er):sub(1, ec)
  return table.concat(parts, le or "\n")
end

return M
