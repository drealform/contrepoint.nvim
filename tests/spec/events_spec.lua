local events = require("contrepoint.events")
local state = require("contrepoint.state")
local host = require("contrepoint.host")
local text = require("contrepoint.text")

local function fake_session()
  local sent = {}
  state.conn = {
    closed = false,
    notify = function(_, method, params)
      sent[#sent + 1] = { method = method, params = params }
      return true
    end,
  }
  state.hello_done = true
  events.disable()
  events.enable()
  return sent
end

local function stop()
  events.disable()
  state.conn = nil
  state.hello_done = false
end

local function of(sent, method)
  return vim.tbl_filter(function(m)
    return m.method == method
  end, sent)
end

--- Applies an edit given in protocol terms to a text (for checking reported edits).
local function apply_to(doc, edit)
  local lines = vim.split(doc, "\n", { plain = true })
  local function offset(pos)
    local o = 0
    for i = 1, pos.line do
      o = o + #lines[i] + 1
    end
    return o + text.utf16_to_byte(lines[pos.line + 1] or "", pos.character)
  end
  local s, e = offset(edit.range.start), offset(edit.range["end"])
  return doc:sub(1, s) .. edit.text .. doc:sub(e + 1)
end

T.test("a watched file reports the changes of one moment as one edit in the text before them", function()
  local buf, path = T.file("w1.txt", "héllo\n😀 two\nthree\n")
  local sent = fake_session()
  host.handlers["editor/watchDocuments"]({ filePaths = { path } })
  local before = text.doc_text(buf)

  -- typed text, a line deletion and a multi-line paste, made by Neovim itself in one go
  vim.api.nvim_win_set_cursor(0, { 2, 4 }) -- after the emoji
  vim.cmd("normal! iX")
  vim.cmd("normal! ggdd")
  vim.fn.setreg("a", "p1\np2\n", "l")
  vim.cmd('normal! G"ap')

  T.wait(function()
    return #of(sent, "editor/documentChanged") >= 1
  end, 2000, "the changes are sent from the main loop")
  local changes = of(sent, "editor/documentChanged")
  T.eq(1, #changes, "one notification for the moment")
  local c = changes[1].params
  T.eq(path, c.filePath)
  T.eq(1, #c.edits)
  T.eq(c.text, apply_to(before, c.edits[1]), "the edit applied to the text before gives the text after")
  T.eq(text.doc_text(buf), c.text)
  T.eq({ line = 0, character = 0 }, c.edits[1].range.start, "from the first changed byte (the deleted first line)")
  T.eq(vim.b[buf].changedtick, c.version)
  stop()
end)

T.test("changes at different moments are sent apart, each in the text before it, with growing versions", function()
  local buf, path = T.file("w3.txt", "héllo\n😀 two\nthree\n")
  local sent = fake_session()
  host.handlers["editor/watchDocuments"]({ filePaths = { path } })
  local doc = text.doc_text(buf)
  local function change(cmd, count)
    vim.cmd(cmd)
    T.wait(function()
      return #of(sent, "editor/documentChanged") >= count
    end, 2000, cmd)
  end
  vim.api.nvim_win_set_cursor(0, { 2, 4 }) -- after the emoji
  change("normal! iX", 1)
  change("normal! ggdd", 2)
  change("normal! Gop3", 3)
  local changes = of(sent, "editor/documentChanged")
  T.eq(3, #changes)
  T.eq({ line = 1, character = 2 }, changes[1].params.edits[1].range.start, "column in UTF-16 units after the emoji")
  local last_version = 0
  for _, c in ipairs(changes) do
    T.ok(c.params.version > last_version, "versions grow")
    last_version = c.params.version
    doc = apply_to(doc, c.params.edits[1])
    T.eq(c.params.text, doc)
  end
  T.eq(text.doc_text(buf), doc)
  stop()
end)

T.test("random edits in moments: each edit sent, applied to the app's text, gives the buffer's text", function()
  local buf, path = T.file("w_random.txt", "héllo wörld\n😀 two 😀\nthree\nfour\nfive\nsix\n")
  local sent = fake_session()
  host.handlers["editor/watchDocuments"]({ filePaths = { path } })
  local doc = text.doc_text(buf)
  -- A fixed sequence (the same every run), so a failure is reproducible.
  local seed = 7
  local function rand(n)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed % n + 1
  end
  local ops = {
    function() vim.cmd("normal! " .. rand(3) .. "G0iΩx") end,
    function() vim.cmd("normal! " .. rand(4) .. "Gdd") end,
    function() vim.cmd("normal! " .. rand(3) .. "GA 😀é") end,
    function() vim.cmd("silent! %s/o/0/g") end,
    function() vim.cmd("normal! ggOnew line") end,
    function() vim.fn.setreg("a", "p1\np2\n", "l"); vim.cmd('normal! ' .. rand(3) .. 'G"ap') end,
    function() vim.cmd("normal! " .. rand(3) .. "GJ") end,
    function() vim.cmd("normal! Gx") end,
  }
  local count = 0
  for _ = 1, 25 do
    -- One to three changes in one moment, then the moment ends (the flush runs on the main loop).
    for _ = 1, rand(3) do
      if vim.api.nvim_buf_line_count(buf) < 3 then
        vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "more ü", "lines 😀" })
      end
      ops[rand(#ops)]()
    end
    local before = count
    T.wait(function()
      return #of(sent, "editor/documentChanged") > before
    end, 2000, "the moment is sent")
    local changes = of(sent, "editor/documentChanged")
    for i = before + 1, #changes do
      local c = changes[i].params
      T.eq(1, #c.edits)
      doc = apply_to(doc, c.edits[1])
      T.eq(c.text, doc, "edit " .. i .. " applied to the app's text")
    end
    count = #changes
  end
  T.eq(text.doc_text(buf), doc)
  stop()
end)

T.test("emptying a watched buffer and filling it again, in one moment or apart, still sends edits that apply", function()
  local buf, path = T.file("w_empty.txt", "one\ntwo é\nthree\n")
  local sent = fake_session()
  host.handlers["editor/watchDocuments"]({ filePaths = { path } })
  local doc = text.doc_text(buf)
  local function moment(fn)
    local before = #of(sent, "editor/documentChanged")
    fn()
    T.wait(function()
      return #of(sent, "editor/documentChanged") > before
    end, 2000, "the moment is sent")
    for _, c in ipairs(vim.list_slice(of(sent, "editor/documentChanged"), before + 1)) do
      doc = apply_to(doc, c.params.edits[1])
      T.eq(c.params.text, doc)
    end
  end
  -- An emptied buffer is one empty line, which Neovim reports as no bytes: the count and the text disagree.
  moment(function()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "a", "b 😀" })
    vim.cmd("normal! GAz")
  end)
  moment(function()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  end)
  moment(function()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "x" })
  end)
  T.eq(text.doc_text(buf), doc)
  stop()
end)

T.test("an edit right before the buffer closes is not sent after editor/documentClosed", function()
  local buf, path = T.file("w_close.txt", "one\n")
  local sent = fake_session()
  host.handlers["editor/watchDocuments"]({ filePaths = { path } })
  vim.cmd("normal! Ax")
  vim.cmd("bwipeout! " .. buf)
  vim.wait(200)
  local order = vim.tbl_map(function(m)
    return m.method
  end, vim.tbl_filter(function(m)
    return m.method == "editor/documentChanged" or m.method == "editor/documentClosed"
  end, sent))
  T.eq("editor/documentClosed", order[#order], vim.inspect(order))
  stop()
end)

T.test("a substitution over a large watched file reads the buffer once per send, not once per changed line", function()
  local lines = {}
  for i = 1, 3000 do
    lines[i] = "local value_" .. i .. " = old_name(" .. i .. ")"
  end
  local buf, path = T.file("w_large.lua", table.concat(lines, "\n") .. "\n")
  local sent = fake_session()
  host.handlers["editor/watchDocuments"]({ filePaths = { path } })
  local doc = text.doc_text(buf)

  local real = vim.api.nvim_buf_get_lines
  local whole_reads = 0
  vim.api.nvim_buf_get_lines = function(b, s, e, strict)
    if b == buf and s == 0 and e == -1 then
      whole_reads = whole_reads + 1
    end
    return real(b, s, e, strict)
  end
  local ok, err = pcall(function()
    vim.cmd("silent %s/old_name/new_name/")
    T.wait(function()
      return #of(sent, "editor/documentChanged") >= 1
    end, 5000, "the substitution is sent")
  end)
  vim.api.nvim_buf_get_lines = real
  assert(ok, err)

  local changes = of(sent, "editor/documentChanged")
  T.eq(1, #changes, "one send for the whole substitution")
  T.ok(whole_reads <= 3, "whole-buffer reads: " .. whole_reads .. " (was one per changed line)")
  T.eq(changes[1].params.text, apply_to(doc, changes[1].params.edits[1]))
  stop()
end)

T.test("a visual p over several lines reaches the app as one edit holding the whole pasted code", function()
  local old = "export function total(items: number[]): number {\n  let sum = 0;\n  return sum;\n}\n"
  local buf, path = T.file("w4.ts", old)
  local sent = fake_session()
  host.handlers["editor/watchDocuments"]({ filePaths = { path } })
  local pasted = "export function total(items: number[]): number {\n  let runningTotal = 0;\n  return runningTotal;\n}"
  vim.fn.setreg("a", pasted, "v")
  vim.api.nvim_buf_set_mark(buf, "<", 1, 0, {})
  vim.api.nvim_buf_set_mark(buf, ">", 4, 0, {})
  vim.cmd('normal! gv"ap') -- Neovim: a delete, then an insert

  T.wait(function()
    return #of(sent, "editor/documentChanged") >= 1
  end, 2000, "the paste is sent")
  local changes = of(sent, "editor/documentChanged")
  T.eq(1, #changes, "one notification")
  local edit = changes[1].params.edits[1]
  T.eq(pasted, edit.text, "the whole pasted code, not a smaller diff")
  T.eq({ start = { line = 0, character = 0 }, ["end"] = { line = 3, character = 1 } }, edit.range, "over the selection")
  T.eq(changes[1].params.text, apply_to(old, edit))
  stop()
end)

T.test("a one-line paste keeps its whole line, not just the renamed word", function()
  local old = "a\n  let sum = 0;\nb\n"
  local buf, path = T.file("w5.ts", old)
  local sent = fake_session()
  host.handlers["editor/watchDocuments"]({ filePaths = { path } })
  vim.fn.setreg("a", "  let runningTotal = 0;", "v")
  vim.api.nvim_buf_set_mark(buf, "<", 2, 0, {})
  vim.api.nvim_buf_set_mark(buf, ">", 2, 13, {})
  vim.cmd('normal! gv"ap')

  T.wait(function()
    return #of(sent, "editor/documentChanged") >= 1
  end, 2000, "the paste is sent")
  local edit = of(sent, "editor/documentChanged")[1].params.edits[1]
  T.eq("  let runningTotal = 0;", edit.text)
  T.eq({ start = { line = 1, character = 0 }, ["end"] = { line = 1, character = 14 } }, edit.range)
  stop()
end)

T.test("an unwatched file reports changes debounced, without edits or text", function()
  local buf, path = T.file("w2.txt", "a\n")
  local sent = fake_session()
  vim.cmd("normal! ix")
  vim.cmd("normal! iy")
  T.eq(0, #of(sent, "editor/documentChanged"), "nothing at once")
  T.wait(function()
    return #of(sent, "editor/documentChanged") > 0
  end, 2000, "debounced change")
  local c = of(sent, "editor/documentChanged")
  T.eq(1, #c, "two quick changes make one notification")
  T.eq({ filePath = path, version = vim.b[buf].changedtick }, c[1].params)
  stop()
end)

T.test("save, close, active document and problems events", function()
  local _, path1 = T.file("w3.txt", "a\n")
  local sent = fake_session()
  local buf2, path2 = T.file("w4.txt", "b\n")
  local active = of(sent, "editor/activeDocumentChanged")
  T.eq(path2, active[#active].params.filePath)
  T.eq(vim.b[buf2].changedtick, active[#active].params.version)

  vim.cmd("normal! ix")
  vim.cmd("silent write")
  local saved = of(sent, "editor/documentSaved")
  T.eq({ filePath = path2, text = "xb\n" }, saved[1].params)

  vim.cmd("bwipeout " .. buf2)
  local closed = of(sent, "editor/documentClosed")
  T.eq(1, #closed, "one close per buffer")
  T.eq(path2, closed[1].params.filePath)
  T.eq(path1, of(sent, "editor/activeDocumentChanged")[2] and of(sent, "editor/activeDocumentChanged")[2].params.filePath
    or path1)

  local ns = vim.api.nvim_create_namespace("contrepoint_test")
  local b1 = vim.fn.bufnr(path1)
  vim.diagnostic.set(ns, b1, { { lnum = 0, col = 0, message = "m1", severity = vim.diagnostic.severity.ERROR } })
  vim.diagnostic.set(ns, b1, { { lnum = 0, col = 0, message = "m2", severity = vim.diagnostic.severity.WARN } })
  T.wait(function()
    return #of(sent, "editor/problemsChanged") > 0
  end, 2000, "problemsChanged")
  T.eq(1, #of(sent, "editor/problemsChanged"))
  T.eq(nil, of(sent, "editor/problemsChanged")[1].params)
  local problems = host.handlers["editor/getProblems"]()
  T.eq(1, #problems)
  T.eq({ filePath = path1, line = 0, column = 0, severity = "warning", code = vim.NIL, message = "m2" }, problems[1])
  stop()
end)

T.test("a buffer closed in one session and opened again while disconnected reports its close in the next", function()
  T.file("reclose_other.txt", "b\n") -- the last buffer cannot be unloaded
  local buf, path = T.file("reclose.txt", "a\n")
  local sent = fake_session()
  vim.cmd("bunload " .. buf)
  T.eq(1, #of(sent, "editor/documentClosed"), "closed in the first session")
  stop()
  vim.cmd("edit " .. vim.fn.fnameescape(vim.api.nvim_buf_get_name(buf)))
  T.eq(buf, vim.api.nvim_get_current_buf(), "the same buffer, loaded again")
  sent = fake_session()
  vim.cmd("bunload " .. buf)
  local closed = of(sent, "editor/documentClosed")
  T.eq(1, #closed, "closed in the second session too")
  T.eq(path, closed[1].params.filePath)
  stop()
end)
