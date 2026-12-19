local diagnostics = require("contrepoint.diagnostics")
local host = require("contrepoint.host")

local answer = host.handlers["editor/getFileDiagnostics"]

--- An in-process language server that answers initialize and nothing else.
local function fake_server()
  return function(dispatchers)
    local closing = false
    return {
      request = function(method, _, callback)
        if method == "initialize" then
          callback(nil, { capabilities = {} })
        else
          callback(nil, vim.NIL)
        end
        return true, 1
      end,
      notify = function()
        return true
      end,
      is_closing = function()
        return closing
      end,
      terminate = function()
        closing = true
        dispatchers.on_exit(0, 15)
      end,
    }
  end
end

T.test("a buffer nothing reports for answers noSource, which goes out as an empty list and the flag", function()
  local _, path = T.file("plain.txt", "hello\n")
  local got = answer({ filePath = path })
  T.eq({ diagnostics = {}, noSource = true }, got)
  local wire = vim.json.encode(got)
  T.ok(wire:find('"diagnostics":[]', 1, true) and wire:find('"noSource":true', 1, true), wire)
end)

T.test("a file no buffer holds answers noSource", function()
  T.eq({ diagnostics = {}, noSource = true }, answer({ filePath = T.tmp .. "/never-opened.lua" }))
end)

T.test("once a source has published for a buffer, even nothing, the answer is the plain list", function()
  local buf, path = T.file("linted.py", "x = 1\n")
  local ns = vim.api.nvim_create_namespace("contrepoint_lint_test")
  vim.diagnostic.set(ns, buf, {})
  T.eq({}, answer({ filePath = path }))
  vim.diagnostic.set(ns, buf, { { lnum = 0, col = 0, message = "bad", severity = vim.diagnostic.severity.ERROR } })
  local got = answer({ filePath = path })
  T.eq(1, #got)
  T.eq("bad", got[1].message)
  T.eq(nil, got.noSource)
end)

T.test("a linter that published for one buffer serves the others of its filetype, opened or not", function()
  local linted = T.file("first.py", "x = 1\n", { filetype = "python" })
  local _, fresh = T.file("second.py", "y = 2\n", { filetype = "python" })
  local _, other = T.file("notes.md", "# notes\n", { filetype = "markdown" })
  T.eq({ diagnostics = {}, noSource = true }, answer({ filePath = fresh }), "before any lint")
  vim.diagnostic.set(vim.api.nvim_create_namespace("contrepoint_ft_test"), linted, {})
  T.eq({}, answer({ filePath = fresh }), "a fresh buffer of a linted filetype")
  T.eq({}, answer({ filePath = T.tmp .. "/third.py" }), "a file no buffer holds, of a linted filetype")
  T.eq({ diagnostics = {}, noSource = true }, answer({ filePath = other }), "another filetype")
end)

T.test("a buffer a language server is attached to answers the plain list", function()
  local buf, path = T.file("served.cs", "class A {}\n")
  T.ok(not diagnostics.has_source(buf), "nothing yet")
  local id = vim.lsp.start({ name = "contrepoint-fake", cmd = fake_server(), root_dir = T.tmp }, { bufnr = buf })
  T.ok(id, "client started")
  T.wait(function()
    return diagnostics.has_source(buf)
  end, 2000, "client attached")
  T.eq({}, answer({ filePath = path }))
  local client = vim.lsp.get_client_by_id(id)
  if vim.fn.has("nvim-0.11") == 1 then
    client:stop(true)
  else
    client.stop(true)
  end
end)
