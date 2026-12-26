local lsp = require("contrepoint.lsp")

local function r(sl, sc, el, ec)
  return { start = { line = sl, character = sc }, ["end"] = { line = el, character = ec } }
end

T.test("hierarchical DocumentSymbol: kinds minus one, children kept", function()
  local result = {
    { name = "Ns", kind = 3, range = r(0, 0, 10, 1), selectionRange = r(0, 10, 0, 12), children = {
      { name = "Foo", detail = "class Foo", kind = 5, range = r(1, 0, 9, 1), selectionRange = r(1, 6, 1, 9), children = {
        { name = "Bar(int)", kind = 6, range = r(2, 2, 4, 3), selectionRange = r(2, 7, 2, 10) },
      } },
    } },
  }
  local out = lsp.convert_symbols(result, nil, "utf-16")
  T.eq(1, #out)
  T.eq(2, out[1].kind, "Namespace 3 -> 2")
  T.eq("Foo", out[1].children[1].name)
  T.eq("class Foo", out[1].children[1].detail)
  T.eq(4, out[1].children[1].kind, "Class 5 -> 4")
  T.eq(5, out[1].children[1].children[1].kind, "Method 6 -> 5")
  T.eq({}, out[1].children[1].children[1].children)
  T.eq("", out[1].detail)
  T.eq(r(1, 6, 1, 9), out[1].children[1].selectionRange)
end)

T.test("SymbolInformation is nested by range containment", function()
  local uri = "file:///x.cs"
  local result = {
    { name = "Bar", kind = 6, containerName = "Foo", location = { uri = uri, range = r(2, 2, 4, 3) } },
    { name = "Foo", kind = 5, location = { uri = uri, range = r(1, 0, 9, 1) } },
    { name = "Baz", kind = 6, containerName = "Foo", location = { uri = uri, range = r(5, 2, 6, 3) } },
    { name = "Other", kind = 5, location = { uri = uri, range = r(11, 0, 12, 1) } },
  }
  local out = lsp.convert_symbols(result, nil, "utf-16")
  T.eq({ "Foo", "Other" }, { out[1].name, out[2].name })
  T.eq({ "Bar", "Baz" }, { out[1].children[1].name, out[1].children[2].name })
  T.eq(5, out[1].children[1].kind)
  T.eq("Foo", out[1].children[1].detail)
  T.eq(r(2, 2, 4, 3), out[1].children[1].selectionRange)
end)

T.test("columns in a utf-8 client are converted to UTF-16", function()
  local lines = { "aé😀x" }
  local result = { { name = "x", kind = 13, range = r(0, 7, 0, 8), selectionRange = r(0, 7, 0, 8) } }
  local out = lsp.convert_symbols(result, lines, "utf-8")
  T.eq(r(0, 4, 0, 5), out[1].range)
  local out32 = lsp.convert_symbols({ { name = "x", kind = 13, range = r(0, 3, 0, 4), selectionRange = r(0, 3, 0, 4) } },
    lines, "utf-32")
  T.eq(r(0, 4, 0, 5), out32[1].range)
end)

T.test("symbol paths: names cleaned, namespaces optional, overloads found", function()
  T.eq("Bar", lsp.clean_name("Bar(int, string)"))
  T.eq("List", lsp.clean_name("List<T>"))
  T.eq({ "Ns", "Foo", "Bar" }, lsp.segments("Ns.Foo.Bar"))
  T.ok(lsp.path_matches({ "Ns", "Foo", "Bar" }, { "Foo", "Bar" }))
  T.ok(lsp.path_matches({ "Foo", "Bar" }, { "Ns", "Foo", "Bar" }), "the server may leave the namespace out")
  T.ok(not lsp.path_matches({ "Bar" }, { "Ns", "Foo", "Bar" }), "a lone member does not match a qualified path")
  T.ok(not lsp.path_matches({ "Ns", "Other", "Bar" }, { "Foo", "Bar" }))
  local tree = {
    { name = "Foo", children = {
      { name = "Bar(int)", children = {} },
      { name = "Bar(string)", children = {} },
      { name = "Baz", children = {} },
    } },
    { name = "Other", children = { { name = "Bar", children = {} } } },
  }
  local found = lsp.find_in_tree(tree, { "Foo", "Bar" })
  T.eq(2, #found, "both overloads")
  T.eq("Bar(int)", found[1].sym.name)
end)

T.test("no language server: symbols answer null", function()
  local _, path = T.file("nolsp.cs", "class A {}\n")
  local done, result = false, "unset"
  lsp.document_symbols(path, function(res)
    done, result = true, res
  end)
  T.wait(function()
    return done
  end, 5000)
  T.eq(nil, result)
  local done2, refs = false, "unset"
  lsp.find_references("A.B", 10, function(res)
    done2, refs = true, res
  end)
  T.wait(function()
    return done2
  end, 5000)
  T.eq(nil, refs)
end)

--- Runs `fn` with lsp.with_buffer answering `buf` and one fake client, and lsp.request answering `result` on the next
--- turn of the loop after `before_answer()`.
local function with_fake_server(buf, result, before_answer, fn)
  local real_with, real_request = lsp.with_buffer, lsp.request
  lsp.with_buffer = function(_, _, cb)
    cb(buf, { { name = "fake", offset_encoding = "utf-16" } })
  end
  lsp.request = function(_, _, _, _, cb)
    vim.schedule(function()
      before_answer()
      cb(result)
    end)
  end
  local ok, err = pcall(fn)
  lsp.with_buffer, lsp.request = real_with, real_request
  T.ok(ok, err)
end

T.test("a buffer wiped before the server answers: symbols and references answer null, nothing throws", function()
  local buf, path = T.file("wiped.cs", "class A { void B() {} }\n")
  local symbols = { { name = "A", kind = 5, range = r(0, 0, 0, 24), selectionRange = r(0, 6, 0, 7), children = {
    { name = "B", kind = 6, range = r(0, 10, 0, 22), selectionRange = r(0, 15, 0, 16) },
  } } }
  local wipe = function()
    vim.cmd("silent! bwipeout! " .. buf)
  end
  with_fake_server(buf, symbols, wipe, function()
    local done, result = false, "unset"
    lsp.document_symbols(path, function(res)
      done, result = true, res
    end)
    T.wait(function()
      return done
    end, 2000, "document_symbols answered")
    T.eq(nil, result)
  end)
  buf, path = T.file("wiped2.cs", "class A { void B() {} }\n")
  with_fake_server(buf, symbols, function()
    vim.cmd("silent! bwipeout! " .. buf)
  end, function()
    local done, result = false, "unset"
    lsp.find_references_in_file(path, "A.B", 10, function(res)
      done, result = true, res
    end)
    T.wait(function()
      return done
    end, 2000, "find_references_in_file answered")
    T.eq(nil, result)
  end)
end)

T.test("a client that answers at once: the reply comes once, no timer is left to start", function()
  local calls = 0
  local client = { name = "sync" }
  client.request = function(_, _, handler)
    handler(nil, { "x" })
    return true, 7
  end
  if vim.fn.has("nvim-0.11") == 1 then
    -- 0.11 calls client:request(method, ...): `self` comes first
    client.request = function(_, _, _, handler)
      handler(nil, { "x" })
      return true, 7
    end
  end
  local got
  lsp.request(client, "test/method", {}, nil, function(res)
    calls = calls + 1
    got = res
  end, 20)
  vim.wait(100)
  T.eq(1, calls)
  T.eq({ "x" }, got)
end)

--- Runs `fn` with lsp.with_buffer answering `buf` and `clients`, and lsp.request answering through `answer(client,
--- method, params, cb)`; every request is recorded in the returned list.
local function with_scripted_server(buf, clients, answer, fn)
  local real_with, real_request = lsp.with_buffer, lsp.request
  local requests = {}
  lsp.with_buffer = function(_, _, cb)
    cb(buf, clients)
  end
  lsp.request = function(client, method, params, _, cb)
    requests[#requests + 1] = { client = client.name, method = method, params = params }
    vim.schedule(function()
      answer(client, method, params, cb)
    end)
  end
  local ok, err = pcall(fn, requests)
  lsp.with_buffer, lsp.request = real_with, real_request
  T.ok(ok, err)
end

local function wait_answer(start)
  local done, result = false, "unset"
  start(function(res)
    done, result = true, res
  end)
  T.wait(function()
    return done
  end, 2000, "answered")
  return result
end

local SYMBOLS = { { name = "A", kind = 5, range = r(0, 0, 0, 24), selectionRange = r(0, 6, 0, 7), children = {
  { name = "B", kind = 6, range = r(0, 10, 0, 22), selectionRange = r(0, 15, 0, 16) },
} } }

T.test("references in a file: null when no request was answered, [] when the server found none", function()
  local buf, path = T.file("refs_unknown.cs", "class A { void B() {} }\n")
  local client = { name = "fake", id = 9001, offset_encoding = "utf-16" }
  for _, case in ipairs({
    { "failed or timed out", function(cb) cb(nil, false) end, nil },
    { "answered null", function(cb) cb(nil, true) end, {} },
    { "answered []", function(cb) cb({}, true) end, {} },
  }) do
    with_scripted_server(buf, { client }, function(_, method, _, cb)
      if method == "textDocument/documentSymbol" then
        cb(SYMBOLS, true)
      else
        case[2](cb)
      end
    end, function()
      local result = wait_answer(function(done)
        lsp.find_references_in_file(path, "A.B", 10, done)
      end)
      T.eq(case[3], result, case[1])
    end)
  end
end)

T.test("document symbols: a server that fails is passed over for the next one", function()
  local buf, path = T.file("symbols_next.cs", "class A { void B() {} }\n")
  local clients = { { name = "broken", id = 9002 }, { name = "good", id = 9003 } }
  with_scripted_server(buf, clients, function(client, _, _, cb)
    if client.name == "broken" then
      cb(nil, false)
    else
      cb(SYMBOLS, true)
    end
  end, function(requests)
    local result = wait_answer(function(done)
      lsp.document_symbols(path, done)
    end)
    T.eq("A", result and result[1].name)
    T.eq({ "broken", "good" }, { requests[1].client, requests[2].client })
  end)
end)

T.test("references in a file go to a server offering them, at the name found on the line", function()
  local buf, path = T.file("refs_other.cs", "class A { void B() {} }\n")
  local symbols_only = { name = "symbols", id = 9004, offset_encoding = "utf-16" }
  local refs = { name = "refs", id = 9005, offset_encoding = "utf-8" }
  local real_get = vim.lsp.get_clients
  vim.lsp.get_clients = function(filter)
    return (filter and filter.method == "textDocument/references") and { refs } or {}
  end
  local ok, err = pcall(with_scripted_server, buf, { symbols_only }, function(_, method, _, cb)
    if method == "textDocument/documentSymbol" then
      cb(SYMBOLS, true)
    else
      cb({ { uri = vim.uri_from_fname(T.tmp .. "/user.cs"), range = r(3, 0, 3, 1) } }, true)
    end
  end, function(requests)
    local result = wait_answer(function(done)
      lsp.find_references_in_file(path, "A.B", 10, done)
    end)
    T.eq(1, #(result or {}))
    T.eq("refs", requests[2].client)
    T.eq({ line = 0, character = 15 }, requests[2].params.position)
  end)
  vim.lsp.get_clients = real_get
  T.ok(ok, err)
end)

T.test("Type.Member with Roslyn's containers: generated members are found, generated files never named", function()
  local vm = vim.uri_from_fname(T.tmp .. "/BoardViewModel.cs")
  local usage = vim.uri_from_fname(T.tmp .. "/Usage.cs")
  local generated = "roslyn-source-generated://1/Demo.BoardViewModel.g.cs?documentId=2"
  local container = "in BoardViewModel (project Demo (net10.0))"
  local function info(name, uri, line, where)
    return { name = name, kind = 7, containerName = where or container, location = { uri = uri, range = r(line, 4, line, 9) } }
  end
  local asked = {}
  local client = { name = "roslyn", id = 9007, config = {}, offset_encoding = "utf-16" }
  local real_get, real_request = vim.lsp.get_clients, lsp.request
  vim.lsp.get_clients = function()
    return { client }
  end
  lsp.request = function(_, method, params, _, cb)
    if method == "workspace/symbol" then
      cb({
        info("title", vm, 8),
        info("Title", generated, 11),
        info("Title", generated, 19, "in __KnownArgs (project Demo (net10.0))"),
        info("Count", vm, 10),
      }, true)
    else
      asked[#asked + 1] = params.textDocument.uri .. ":" .. params.position.line
      cb({ { uri = usage, range = r(4, 50, 4, 55) }, { uri = generated, range = r(30, 1, 30, 6) } }, true)
    end
  end
  local ok, err = pcall(function()
    local function refs(symbol)
      return wait_answer(function(done)
        lsp.find_references(symbol, 10, function(sites)
          done(sites or false)
        end)
      end)
    end
    for _, symbol in ipairs({ "BoardViewModel.Title", "Demo.BoardViewModel.Title" }) do
      asked = {}
      local sites = refs(symbol)
      T.eq({ generated .. ":11" }, asked, symbol .. ": asked at the generated property, not the field or another type's")
      T.eq({ 4 }, vim.tbl_map(function(s) return s.line end, sites or {}), symbol .. ": only the site in a real file")
    end
    asked = {}
    refs("BoardViewModel.Count")
    T.eq({ vm .. ":10" }, asked, "an ordinary property")
    T.eq(false, refs("BoardViewModel.Nope"))
    T.eq(false, refs("Other.Title"))
    local function files(name)
      return wait_answer(function(done)
        lsp.find_declaration_files(name, function(found)
          done(found or false)
        end)
      end)
    end
    T.eq(false, files("Title"), "declared in a generated file only")
    T.eq(1, #files("Count"))
  end)
  vim.lsp.get_clients, lsp.request = real_get, real_request
  T.ok(ok, err)
end)

T.test("a file loaded for a server: a buffer the user listed stays listed, one made for it is not", function()
  local listed = T.tmp .. "/listed_unloaded.cs"
  local fresh = T.tmp .. "/fresh_unloaded.cs"
  for _, p in ipairs({ listed, fresh }) do
    local f = assert(io.open(p, "wb"))
    f:write("class A {}\n")
    f:close()
  end
  vim.cmd("badd " .. vim.fn.fnameescape(listed))
  local user_buf = vim.fn.bufnr(listed)
  T.ok(vim.bo[user_buf].buflisted and not vim.api.nvim_buf_is_loaded(user_buf), "listed, not loaded")
  local real_get = vim.lsp.get_clients
  vim.lsp.get_clients = function()
    return { { name = "fake", id = 9006, config = {} } }
  end
  local ok, err = pcall(function()
    for _, case in ipairs({ { listed, true }, { fresh, false } }) do
      local got = wait_answer(function(done)
        lsp.with_buffer(case[1], "textDocument/documentSymbol", function(b)
          done(b or false)
        end, 300)
      end)
      T.ok(got, "a buffer for " .. case[1])
      T.eq(case[2], vim.bo[got].buflisted, case[1])
    end
  end)
  vim.lsp.get_clients = real_get
  T.ok(ok, err)
end)
