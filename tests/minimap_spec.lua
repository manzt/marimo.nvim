local t = require("helpers")
local layout = require("marimo.ui.minimap.graph").layout

local function drawing(order, cells, row, compact)
  return vim.tbl_map(function(glyph) return glyph.before .. glyph.node .. glyph.after end, layout(order, cells, row, compact))
end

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

  ["both rails branch in notebook order, including a dependency below its consumer"] = function()
    t.eq({
      " ●─╮       ",
      " ●─┤       ",
      "   ├─●─╮   ",
      "   │   ├─●╴",
      " ●─╯   │   ",
      "       ╰─● ",
      "        ╶● ",
    }, drawing({ "a", "b", "c", "d", "e", "f", "g" }, {
      c = { parents = { "a", "b", "e", "removed" } },
      d = { parents = { "c" } },
      f = { parents = { "c" } },
      g = { parents = { "d" } },
    }, 3))
  end,

  ["a two-way cycle joins both rails and explicit parent IDs take precedence over names"] = function()
    t.eq({
      "   ╭─●─╮   ",
      "   │ · │   ",
      "   ╰─●─╯   ",
    }, drawing({ "a", "b", "c" }, {
      a = { defs = { "x" }, refs = { "z" } },
      b = { parents = {}, refs = { "x" } },
      c = { defs = { "z" }, refs = { "x", "z" } },
    }, 1))
  end,

  ["a focused chain shifts every relative and shows the connections beyond its direct neighbors"] = function()
    local order = { "first", "parent", "focus", "child", "last", "other", "other2", "markdown" }
    local cells = {
      parent = { parents = { "first" } }, focus = { parents = { "parent" } },
      child = { parents = { "focus" } }, last = { parents = { "child" } },
      other2 = { parents = { "other" } },
    }
    t.eq({
      " ●╴      ",
      "╶●─╮     ",
      "   ╰●╮   ",
      "     ╰─●╴",
      "      ╶● ",
      "    ●    ",
      "    ●    ",
      "    ·    ",
    }, drawing(order, cells, 3, true))
    t.eq({
      "     ●╴    ",
      "    ╶●╴    ",
      "    ╶●╴    ",
      "    ╶●╴    ",
      "    ╶●     ",
      "     ●╴    ",
      "    ╶●     ",
      "     ·     ",
    }, drawing(order, cells))
  end,

  ["a cell reachable in both directions stays centered even if only one hop is direct"] = function()
    t.eq({
      "   ╭─●─╮   ",
      "   │╶●─╯   ",
      "   ╰─●╴    ",
    }, drawing({ "a", "b", "c" }, {
      a = { parents = { "c" } }, b = { parents = { "a" } }, c = { parents = { "b" } },
    }, 1))
  end,
}
