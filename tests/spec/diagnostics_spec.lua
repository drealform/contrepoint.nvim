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
  end, nil, "client attached")
  T.eq({}, answer({ filePath = path }))
  local client = vim.lsp.get_client_by_id(id)
  if vim.fn.has("nvim-0.11") == 1 then
    client:stop(true)
  else
    client.stop(true)
  end
end)

T.test("restart: the servers of the buffers with errors start again, no others", function()
  local diagnostics = require("contrepoint.diagnostics")
  if not diagnostics.can_restart_servers() then
    T.eq(false, diagnostics.restart_servers(), "an older Neovim offers no restart")
    return
  end
  -- A server in this process: it answers every request with an empty result and counts its starts.
  local starts = {}
  local function server(name)
    return function(dispatchers)
      starts[name] = (starts[name] or 0) + 1
      local closing = false
      -- Neovim starts the server again only once this one says it has ended.
      local function close()
        if closing then
          return
        end
        closing = true
        vim.schedule(function()
          dispatchers.on_exit(0, 0)
        end)
      end
      return {
        request = function(method, _, callback)
          callback(nil, method == "initialize" and { capabilities = {} } or vim.NIL)
          return true, 1
        end,
        notify = function(method)
          if method == "exit" then
            close()
          end
          return true
        end,
        is_closing = function()
          return closing
        end,
        terminate = close,
      }
    end
  end
  local broken = T.file("Broken.cs", "class A {}\n")
  vim.lsp.start({ name = "with errors", cmd = server("with errors") }, { bufnr = broken })
  local fine = T.file("Fine.cs", "class B {}\n")
  vim.lsp.start({ name = "fine", cmd = server("fine") }, { bufnr = fine })
  T.eq(false, diagnostics.restart_servers(), "no errors, nothing to restart")

  local ns = vim.api.nvim_create_namespace("contrepoint.restart.test")
  vim.diagnostic.set(ns, broken, { { lnum = 0, col = 0, message = "not found", severity = vim.diagnostic.severity.ERROR } })
  T.eq(true, require("contrepoint.host").handlers["editor/restartLanguageServer"]({}))
  T.wait(function()
    return starts["with errors"] == 2
  end, 30000, "the server with errors started again")
  T.eq(1, starts.fine, "the other server was left alone")
  vim.diagnostic.reset(ns, broken)
  for _, client in ipairs(vim.lsp.get_clients()) do
    client:stop(true)
  end
end)
