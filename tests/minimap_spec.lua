local t = require("helpers")
local layout = require("marimo.ui.minimap.graph").layout

return {
  ["module-only edges disappear while ordinary definitions and mixed dependencies stay"] = function()
    local model = t.live()
    model.records.cell.a = t.cell("a", "from package import helpers, value", 1)
    local defs = { "helpers", "value" }
    local cells = {
      a = { defs = defs, refs = {} },
      b = { defs = {}, parents = { "a" }, refs = { "helpers" } },
      c = { defs = {}, parents = { "a" }, refs = { "helpers", "value" } },
      d = { defs = {}, parents = { "a" }, refs = {} },
      e = { defs = {}, refs = { "helpers" } },
    }
    model.analysis = { document_etag = model.doc.etag, cells = cells }
    local dependencies = require("marimo.app.minimap").dependencies
    t.eq(cells, dependencies(model), "a from-import has unknown type before execution")
    model.records.execution.run = { cell_id = "a", code_fingerprint = model.records.cell.a.code_fingerprint }
    model.records.variable.helpers = { name = "helpers", type = "module", execution_id = "run" }
    local graph = dependencies(model)
    t.eq({ "value" }, graph.a.defs)
    t.eq({}, graph.b.parents)
    t.eq({ "a" }, graph.c.parents)
    t.eq({ "a" }, graph.d.parents)
    t.eq("·", layout({ "a", "e" }, graph)[2].node, "a host providing only refs also omits module edges")
    t.eq(defs, model.analysis.cells.a.defs)
    t.eq({ "a" }, model.analysis.cells.b.parents, "execution and LSP keep the original edge")
    model.records.cell.a = t.cell("a", "helpers = 1\nvalue = 2", 2)
    t.eq(cells, dependencies(model), "an older execution cannot type a new definition")
  end,
}
