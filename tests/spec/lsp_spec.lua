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
