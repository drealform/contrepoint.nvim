-- A tiny test runner, no framework:   nvim --headless -u NONE -l tests/run.lua [name filter]
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.o.swapfile = false
vim.o.shadafile = "NONE"
vim.o.hidden = true
-- Files without a line ending (or empty) read as unix on every platform; Neovim on Windows defaults to dos first.
vim.o.fileformats = "unix,dos"

local tests = {}
local current_file = ""

_G.T = {}

function T.test(name, fn)
  tests[#tests + 1] = { name = current_file .. ": " .. name, fn = fn }
end

local function fmt(v)
  return type(v) == "string" and string.format("%q", v) or vim.inspect(v)
end

function T.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    error(string.format("%sexpected %s, got %s", msg and (msg .. ": ") or "", fmt(expected), fmt(actual)), 2)
  end
end

function T.ok(cond, msg)
  if not cond then
    error(msg or "expected a true value", 2)
  end
end

--- Waits on the event loop (tests only) until `cond()` is true. The limit only ends a hang: a slow machine is well
--- within it.
function T.wait(cond, ms, msg)
  if not vim.wait(ms or 30000, cond, 10) then
    error("timed out: " .. (msg or "condition"), 2)
  end
end

T.tmp = vim.fn.tempname()
vim.fn.mkdir(T.tmp, "p")

--- A file with `content` opened in the current window; returns the buffer and its path as the plugin sends it
--- (backslashes on Windows).
function T.file(name, content, opts)
  local path = T.tmp .. "/" .. name
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
  vim.cmd("edit! " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  for k, v in pairs(opts or {}) do
    vim.bo[buf][k] = v
  end
  return buf, require("contrepoint.paths").to_wire(path)
end

function T.read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local filter = _G.arg and _G.arg[1] or nil
local spec_dir = root .. "/tests/spec"
for _, file in ipairs(vim.fn.glob(spec_dir .. "/*_spec.lua", false, true)) do
  current_file = vim.fn.fnamemodify(file, ":t:r")
  dofile(file)
end

-- Every line is flushed, so a run that hangs still shows how far it got; in CI each test is named before it runs.
local announce = (os.getenv("CI") or "") ~= ""
local function say(...)
  io.write(...)
  io.stdout:flush()
end

local passed, failed = 0, 0
for _, t in ipairs(tests) do
  if not filter or t.name:find(filter, 1, true) then
    if announce then
      say("run  ", t.name, "\n")
    end
    vim.cmd("silent! %bwipeout!")
    local ok, err = xpcall(t.fn, debug.traceback)
    if ok then
      passed = passed + 1
      say("ok   ", t.name, "\n")
    else
      failed = failed + 1
      say("FAIL ", t.name, "\n    ", (tostring(err):gsub("\n", "\n    ")), "\n")
    end
  end
end
say(string.format("\n%d passed, %d failed\n", passed, failed))
vim.fn.delete(T.tmp, "rf")
os.exit(failed == 0 and 0 or 1)
