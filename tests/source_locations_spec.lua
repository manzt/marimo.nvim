local t = require("helpers")
local source = require("marimo.lib.source_locations")

return {
  ["a cell finding matches only its exact byte range in a unique exported body"] = function()
    local lines = {
      "@app.cell(hide_code=True)", "async def _(", "    x,", "):",
      "    if x:", "        café: str = 1", "    return",
      "if __name__ == '__main__':", "    if x:", "        café: str = 1",
    }
    local lines_in_cell = { "if x:", "    café: str = 1" }
    local diagnostic = { lnum = 1, col = 17, end_lnum = 1, end_col = 18, source = "ty", code = "invalid-assignment", message = "Expected str", severity = "error" }
    local cells = { a = { lines = lines_in_cell, served = { ty = { diagnostic } } } }
    local function matches(row)
      local file = { lnum = row, col = 21, end_lnum = row, end_col = 22, source = "ty", code = diagnostic.code, message = diagnostic.message, severity = 1 }
      return source.contains(source.index(lines, cells), "ty", file)
    end
    t.eq(true, matches(5))
    t.eq(false, matches(9))
    lines_in_cell[1] = "if other:"
    t.eq(false, matches(5))
    lines_in_cell[1] = "if x:"
    vim.list_extend(lines, vim.list_slice(lines, 1, 7))
    t.eq(false, matches(5))
  end,
}
