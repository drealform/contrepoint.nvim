local open = require("contrepoint.open")
local paths = require("contrepoint.paths")

--- A file and a swap file for it in `dir`, made by a second Neovim with an unsaved change in it (Neovim asks only
--- about such a swap file: one without changes it deletes, and one of a running Neovim its own default answers). With
--- `keep_running` false the second Neovim is killed, so the swap file is one left by a crash; otherwise it still runs.
local function swapped_file(name, keep_running)
  local dir = T.tmp .. "/swap-" .. name
  vim.fn.mkdir(dir, "p")
  local path = T.tmp .. "/" .. name
  local f = assert(io.open(path, "w"))
  f:write("held\n")
  f:close()
  -- The marker is written after :preserve, so the change is in the swap file before anything stops this Neovim (the
  -- swap file itself appears as soon as the file loads, before the change).
  local ready = dir .. "/ready"
  local job = vim.fn.jobstart({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE",
    "--cmd", "set directory=" .. vim.fn.fnameescape(dir) .. "// swapfile updatecount=200",
    "-c", "normal! iunsaved ", "-c", "preserve",
    "-c", "call writefile([], " .. vim.fn.string(ready) .. ")", path })
  T.ok(job > 0, "the second Neovim started")
  T.wait(function()
    return vim.uv.fs_stat(ready) ~= nil and #vim.fn.glob(dir .. "/*.sw?", false, true) > 0
  end, 10000, "its swap file, with the change preserved")
  if not keep_running then
    -- A real crash: jobstop first closes the job's input, and a Neovim that sees it end can shut down and delete
    -- its swap file (it did on macOS). A killed process runs no cleanup (TerminateProcess on Windows).
    vim.uv.kill(vim.fn.jobpid(job), "sigkill")
    vim.fn.jobwait({ job }, 5000)
    T.ok(#vim.fn.glob(dir .. "/*.sw?", false, true) > 0, "the swap file outlives the killed Neovim")
    job = nil
  end
  return path, dir, job
end

--- Runs `fn` with swap files on in `dir` ('nvim -l' turns them off) and 'shortmess' as given, then restores.
local function with_swap(dir, shortmess_a, fn)
  local old = { swapfile = vim.o.swapfile, directory = vim.o.directory, shortmess = vim.o.shortmess, uc = vim.o.updatecount }
  vim.o.updatecount = 200
  vim.o.swapfile = true
  vim.o.directory = dir .. "//"
  if shortmess_a then
    vim.opt.shortmess:append("A")
  else
    vim.opt.shortmess:remove("A")
  end
  local ok, err = pcall(fn)
  vim.cmd("silent! %bwipeout!")
  vim.o.swapfile, vim.o.directory, vim.o.shortmess, vim.o.updatecount = old.swapfile, old.directory, old.shortmess, old.uc
  if not ok then
    error(err, 0)
  end
end

T.test("a swap file left by a crash stops the open, without a prompt: the app is told why and nothing opens", function()
  local path, dir = swapped_file("crashed.txt", false)
  with_swap(dir, false, function()
    local before = vim.api.nvim_get_current_buf()
    local ok, err = pcall(open.edit, "edit", path)
    T.ok(not ok, "the open was refused")
    T.ok(tostring(err):find("swap file", 1, true) ~= nil, tostring(err))
    T.ok(tostring(err):find("crashed.txt", 1, true) ~= nil, tostring(err))
    T.eq(before, vim.api.nvim_get_current_buf())
    -- No empty buffer bearing the file's name is left behind (writing it would empty the file).
    local named = {}
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.fs.normalize(vim.api.nvim_buf_get_name(b)) == vim.fs.normalize(path) then
        named[#named + 1] = b
      end
    end
    T.eq({}, named)
  end)
end)

T.test("a swap file of a running Neovim keeps Neovim's own choice (it edits, W325)", function()
  local path, dir, job = swapped_file("running.txt", true)
  local ok, err
  with_swap(dir, false, function()
    ok, err = pcall(open.edit, "edit", path)
    if ok then
      T.eq(paths.key(path), paths.key(vim.api.nvim_buf_get_name(0)))
    end
  end)
  vim.fn.jobstop(job)
  T.ok(ok, tostring(err))
end)

T.test("'shortmess' holding A (no swap-file question) is kept: the file opens", function()
  local path, dir = swapped_file("quiet.txt", false)
  with_swap(dir, true, function()
    open.edit("edit", path)
    T.eq(paths.key(path), paths.key(vim.api.nvim_buf_get_name(0)))
  end)
end)

T.test("a file with no swap file opens as before", function()
  local path = T.tmp .. "/free.txt"
  local f = assert(io.open(path, "w"))
  f:write("free\n")
  f:close()
  open.edit("edit", path)
  T.eq(paths.key(path), paths.key(vim.api.nvim_buf_get_name(0)))
end)

T.test("showDocument follows :drop: a window in another tab page is gone to; a buffer that cannot be left is split", function()
  local show = require("contrepoint.host").handlers["editor/showDocument"]
  vim.cmd("silent! %bwipeout!")
  local target = T.tmp .. "/drop_target.txt"
  local f = assert(io.open(target, "w"))
  f:write("t\n")
  f:close()
  local buf = T.file("drop_first.txt", "x\n")
  show({ filePath = target })
  local target_buf = vim.api.nvim_get_current_buf()
  vim.cmd("tabnew")
  show({ filePath = target })
  T.eq(1, vim.fn.tabpagenr(), "back in the tab page showing it")
  T.eq(target_buf, vim.api.nvim_get_current_buf())
  vim.cmd("tabonly")

  -- A changed buffer with 'nohidden' in no other window: :edit would refuse (E37), so the window is split.
  vim.api.nvim_set_current_buf(buf)
  vim.cmd("only")
  vim.cmd("silent! bwipeout " .. target_buf)
  local hidden = vim.o.hidden
  vim.o.hidden = false
  local ok, err = pcall(function()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "changed" })
    show({ filePath = target })
    T.eq(2, #vim.api.nvim_tabpage_list_wins(0), "split")
    T.eq(paths.key(target), paths.key(vim.api.nvim_buf_get_name(0)))
    T.ok(#vim.fn.win_findbuf(buf) == 1, "the changed buffer is still shown")
  end)
  vim.o.hidden = hidden
  vim.bo[buf].modified = false
  vim.cmd("only")
  T.ok(ok, err)
end)


T.test("lsp: a file with a crashed Neovim's swap file is loaded for a server without the swap prompt", function()
  local lsp = require("contrepoint.lsp")
  local path, dir = swapped_file("held_for_lsp.lua", false)
  local real_get = vim.lsp.get_clients
  vim.lsp.get_clients = function()
    return { { name = "fake", id = 9007, config = {} } }
  end
  local asked
  local group = vim.api.nvim_create_augroup("ContrepointTestSwapAsk", { clear = true })
  with_swap(dir, false, function()
    -- Registered after the plugin's own: a prompt would be answered here (quit) instead of holding the test.
    vim.api.nvim_create_autocmd("SwapExists", {
      group = group,
      callback = function()
        asked = true
        vim.v.swapchoice = "q"
      end,
    })
    local got
    lsp.with_buffer(path, "textDocument/documentSymbol", function(b)
      got = b or false
    end, 300)
    T.wait(function()
      return got ~= nil
    end, 2000, "an answer")
    T.ok(got, "a buffer")
    T.eq(nil, asked, "no swap prompt")
    T.eq({ "held" }, vim.api.nvim_buf_get_lines(got, 0, -1, false))
    T.eq(false, vim.bo[got].swapfile)
  end)
  vim.api.nvim_del_augroup_by_id(group)
  vim.lsp.get_clients = real_get
end)

T.test("lsp: a buffer of the user's, unloaded, with a crashed Neovim's swap file loads without the swap prompt", function()
  -- bufload() never asks about a swap file (:help bufload()): the user's buffer is loaded as it is, swap file kept.
  local lsp = require("contrepoint.lsp")
  local path, dir = swapped_file("users_held_for_lsp.lua", false)
  local real_get = vim.lsp.get_clients
  vim.lsp.get_clients = function()
    return { { name = "fake", id = 9008, config = {} } }
  end
  local asked
  local group = vim.api.nvim_create_augroup("ContrepointTestSwapAskUsers", { clear = true })
  local ok, err = pcall(with_swap, dir, false, function()
    -- A prompt would be answered here (quit) instead of holding the test.
    vim.api.nvim_create_autocmd("SwapExists", {
      group = group,
      callback = function()
        asked = true
        vim.v.swapchoice = "q"
      end,
    })
    local users = vim.fn.bufadd(path)
    vim.bo[users].buflisted = true
    T.ok(not vim.api.nvim_buf_is_loaded(users), "listed, not loaded")
    local got
    lsp.with_buffer(path, "textDocument/documentSymbol", function(b)
      got = b or false
    end, 300)
    T.wait(function()
      return got ~= nil
    end, 2000, "an answer")
    T.eq(nil, asked, "no swap prompt")
    T.eq(users, got, "the user's buffer")
    T.eq({ "held" }, vim.api.nvim_buf_get_lines(got, 0, -1, false))
    T.eq(true, vim.bo[got].buflisted, "still listed")
    T.eq(true, vim.bo[got].swapfile, "its swap file setting kept")
  end)
  vim.api.nvim_del_augroup_by_id(group)
  vim.lsp.get_clients = real_get
  T.ok(ok, err)
end)
