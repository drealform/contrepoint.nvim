local function load_plugin_file()
  vim.g.loaded_contrepoint = nil
  dofile(vim.api.nvim_get_runtime_file("plugin/contrepoint.lua", false)[1])
end

--- Types `keys` as a user would (abbreviations apply to typed keys only).
local function type_keys(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
end

local function notified(fn)
  local said = {}
  local real = vim.notify
  vim.notify = function(msg)
    said[#said + 1] = msg
  end
  local ok, err = pcall(fn)
  vim.notify = real
  assert(ok, err)
  return table.concat(said, "\n")
end

T.test(":contrepoint and :cpoint typed at the start of a command line run :Contrepoint", function()
  load_plugin_file()
  for _, typed in ipairs({ ":contrepoint status<CR>", ":cpoint status<CR>", ":Contr status<CR>" }) do
    local said = notified(function()
      type_keys(typed)
    end)
    T.ok(said:find("Contrepoint: ", 1, true), typed .. " -> " .. said)
    T.ok(not said:find("E492", 1, true), typed .. " is a command")
  end
end)

T.test("the abbreviations leave searches and later words alone", function()
  load_plugin_file()
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "cpoint here", "contrepoint there" })
  type_keys('/cpoint<CR>')
  T.eq("cpoint", vim.fn.getreg("/"), "a search keeps the word")
  type_keys(':let g:cp_typed = "cpoint contrepoint"<CR>')
  T.eq("cpoint contrepoint", vim.g.cp_typed, "a later word keeps its spelling")
end)
