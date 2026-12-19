local host = require("contrepoint.host")
local highlight = require("contrepoint.highlight")

T.test("one highlight at a time, kinds and clear", function()
  highlight.define_groups()
  local buf, path = T.file("h1.txt", "aé😀b\nline two\n")
  local set = host.handlers["editor/setHighlight"]
  set({ filePath = path, range = { start = { line = 0, character = 1 }, ["end"] = { line = 0, character = 4 } }, kind = "change" })
  local h = highlight.get()
  T.eq({ buf = buf, row = 0, col = 1, end_row = 0, end_col = 7, group = "ContrepointChange" }, h)

  set({ filePath = path, range = { start = { line = 1, character = 0 }, ["end"] = { line = 2, character = 0 } }, kind = "delete" })
  h = highlight.get()
  T.eq("ContrepointDelete", h.group)
  T.eq(1, h.row)
  T.eq(1, #vim.api.nvim_buf_get_extmarks(buf, highlight.ns, 0, -1, {}), "the earlier highlight is gone")

  set({ filePath = path, range = nil, kind = "change" })
  T.eq(0, #vim.api.nvim_buf_get_extmarks(buf, highlight.ns, 0, -1, {}))

  set({ filePath = path, range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }, kind = "change" })
  T.eq(1, #vim.api.nvim_buf_get_extmarks(buf, highlight.ns, 0, -1, {}), "an insertion point marks its line")
  host.handlers["editor/clearHighlights"]()
  T.eq(0, #vim.api.nvim_buf_get_extmarks(buf, highlight.ns, 0, -1, {}))
  T.eq(nil, highlight.get())
end)

T.test("the highlight groups link by default and can be overridden", function()
  vim.api.nvim_set_hl(0, "ContrepointChange", { fg = "#ff0000" })
  highlight.define_groups()
  T.eq(0xff0000, vim.api.nvim_get_hl(0, { name = "ContrepointChange" }).fg)
  T.eq("DiffDelete", vim.api.nvim_get_hl(0, { name = "ContrepointDelete" }).link)
end)

T.test("confirm answers asynchronously from a floating picker", function()
  local ui = require("contrepoint.ui")
  local answer
  ui.confirm("Delete the file?\nIt goes to the trash.", "Delete", "Keep", function(yes)
    answer = yes
  end)
  T.eq(nil, answer, "returns before the user picks")
  vim.api.nvim_feedkeys("1", "x", false)
  T.eq(true, answer)
  answer = nil
  ui.confirm("Again?", "Yes", "No", function(yes)
    answer = yes
  end)
  vim.api.nvim_feedkeys("q", "x", false)
  T.eq(false, answer, "closing the picker declines")
end)

T.test("choose answers the picked index asynchronously, nil when closed", function()
  local ui = require("contrepoint.ui")
  local answer, done
  local function cb(index)
    answer, done = index, true
  end
  ui.choose("Use the repository?", { "Use it", "Open it", "Never ask" }, cb)
  T.eq(nil, done, "returns before the user picks")
  vim.api.nvim_feedkeys("3", "x", false)
  T.eq(2, answer)
  answer, done = nil, nil
  ui.choose("Again?", { "a", "b" }, cb)
  vim.api.nvim_feedkeys("1", "x", false)
  T.eq(0, answer)
  answer, done = "unset", nil
  ui.choose("Closed?", { "a", "b", "c" }, cb)
  vim.api.nvim_feedkeys("q", "x", false)
  T.eq(true, done)
  T.eq(nil, answer, "closing the picker answers nil")
end)

T.test("choose answers the index picked among options that read alike", function()
  local ui = require("contrepoint.ui")
  local answer
  ui.choose("Which one?", { "Same", "Same", "Other" }, function(index)
    answer = index
  end)
  vim.api.nvim_feedkeys("2", "x", false)
  T.eq(1, answer, "the second of two equal labels, by key")
  answer = nil
  ui.choose("Which one?", { "Same", "Same" }, function(index)
    answer = index
  end)
  vim.api.nvim_feedkeys("j\r", "x", false)
  T.eq(1, answer, "the second of two equal labels, by cursor")
end)

T.test("editor/choose replies with the index, or null when closed", function()
  local host = require("contrepoint.host")
  local reply_value, replied
  local r = host.handlers["editor/choose"]({ question = "Which?", options = { "x", "y" } }, function(v)
    reply_value, replied = v, true
  end)
  T.eq(require("contrepoint.rpc").ASYNC, r)
  vim.api.nvim_feedkeys("2", "x", false)
  T.eq(1, reply_value)
  replied = nil
  host.handlers["editor/choose"]({ question = "Which?", options = { "x", "y" } }, function(v)
    reply_value, replied = v, true
  end)
  vim.api.nvim_feedkeys("q", "x", false)
  T.eq(true, replied)
  T.eq(vim.NIL, reply_value)
end)

T.test("showDiff opens both files in diff mode in a new tab with labels", function()
  local _, left = T.file("d1.txt", "a\nb\n")
  local _, right = T.file("d2.txt", "a\nc\n")
  local tabs = #vim.api.nvim_list_tabpages()
  require("contrepoint.host").handlers["editor/showDiff"]({ leftPath = left, rightPath = right, title = "My change",
    leftLabel = "Before", rightLabel = "After" })
  T.eq(tabs + 1, #vim.api.nvim_list_tabpages())
  local wins = vim.api.nvim_tabpage_list_wins(0)
  T.eq(2, #wins)
  T.ok(vim.wo[wins[1]].diff and vim.wo[wins[2]].diff)
  T.eq("My change — Before", vim.wo[wins[1]].winbar)
  T.eq("My change — After", vim.wo[wins[2]].winbar)
  vim.cmd("tabclose")
end)

T.test("editor/choose without options is invalid params", function()
  local rpc = require("contrepoint.rpc")
  for _, params in ipairs({ {}, { options = {} }, { options = "x" } }) do
    local ok, err = pcall(host.handlers["editor/choose"], params, function() end)
    T.ok(not ok)
    T.eq(rpc.INVALID_PARAMS, type(err) == "table" and err.code or err, vim.inspect(params))
  end
end)
