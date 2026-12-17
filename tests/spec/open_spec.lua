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
  local job = vim.fn.jobstart({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE",
    "--cmd", "set directory=" .. vim.fn.fnameescape(dir) .. "// swapfile updatecount=200",
    "-c", "normal! iunsaved ", "-c", "preserve", path })
  T.ok(job > 0, "the second Neovim started")
  T.wait(function()
    return #vim.fn.glob(dir .. "/*.sw?", false, true) > 0
  end, 10000, "its swap file")
  if not keep_running then
    vim.fn.jobstop(job)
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
  open.edit("drop", path)
  T.eq(paths.key(path), paths.key(vim.api.nvim_buf_get_name(0)))
end)
