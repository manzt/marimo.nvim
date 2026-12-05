local t = require("helpers")
local source = require("marimo.ui.source_diagnostics")
local api = vim.api

return {
  ["a notebook filters existing and incoming file reports and releases the latest report"] = function()
    local buf = api.nvim_create_buf(true, false)
    local path = vim.fn.tempname() .. ".py"
    api.nvim_buf_set_name(buf, path)
    api.nvim_buf_set_lines(buf, 0, -1, false, { "import marimo", "@app.cell", "def _():", "    x = 1", "    return" })
    local nb = { program = { model = { book = { file = path } } }, buf = 99 }
    local cell = { lnum = 0, col = 4, end_lnum = 0, end_col = 5, source = "ty", message = "expected str", severity = "error" }
    local frame = { spans = { { id = "a", lines = { "x = 1" } } }, cells = { a = { served = { ty = { cell } } } } }
    local ns = api.nvim_create_namespace("nvim.lsp.ty.912.ty")
    local other = api.nvim_create_namespace("test.file-lint")
    local shared = { lnum = 3, col = 8, end_lnum = 3, end_col = 9, source = "ty", message = cell.message, severity = 1 }
    local unique = { lnum = 0, message = "missing import" }
    local function rows()
      return vim.tbl_map(function(d) return d.lnum end, vim.diagnostic.get(buf, { namespace = ns }))
    end
    local ok, err = pcall(function()
      vim.diagnostic.set(ns, buf, { shared, unique })
      source.draw(nb, frame)
      t.eq({ 0 }, rows())
      vim.diagnostic.set(ns, buf, { shared })
      t.eq({}, rows())
      vim.diagnostic.reset(other, buf)
      source.close(nb)
      t.eq({ 3 }, rows())
      for _, clear in ipairs({
        function() vim.diagnostic.set(ns, buf, {}) end,
        function() vim.diagnostic.reset(ns, buf) end,
      }) do
        vim.diagnostic.set(ns, buf, { shared })
        source.draw(nb, frame)
        clear()
        source.close(nb)
        t.eq({}, rows())
      end
    end)
    source.close(nb)
    api.nvim_buf_delete(buf, { force = true })
    assert(ok, err)
  end,
}
