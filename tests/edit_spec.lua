local t = require("helpers")
local marimo = require("marimo")
local discovery = require("marimo.discovery")

return {
  ["MarimoEdit writes named notebook buffers before connecting"] = function()
    local api = vim.api
    local file = vim.fn.tempname() .. ".py"
    local text_file = file .. ".txt"
    local original = api.nvim_get_current_buf()
    local buf = api.nvim_create_buf(true, false)
    api.nvim_set_current_buf(buf)
    local input, notebooks, attach = vim.ui.input, discovery.notebooks, marimo.attach
    vim.ui.input = function() error("unexpected filename prompt") end
    discovery.notebooks = function(reply)
      reply({ { file = api.nvim_buf_get_name(buf) } }, {}, {})
    end
    local opened = {}
    marimo.attach = function(book) opened[#opened + 1] = vim.fn.readfile(book.file) end
    local ok, err = pcall(function()
      vim.cmd.runtime("plugin/marimo.lua")
      vim.cmd.MarimoEdit()
      t.eq("", api.nvim_buf_get_name(buf))
      t.eq({}, opened)

      vim.cmd.file({ args = { file } })
      vim.cmd.MarimoEdit()
      api.nvim_buf_set_lines(buf, 0, -1, false, { "# A pending edit" })
      vim.cmd.MarimoEdit()
      t.eq({ {}, { "# A pending edit" } }, opened)
      t.eq(false, vim.bo[buf].modified)

      vim.cmd.file({ args = { text_file } })
      vim.cmd.write()
      api.nvim_buf_set_lines(buf, 0, -1, false, { "pending" })
      vim.cmd.MarimoEdit()
      t.eq({ "# A pending edit" }, vim.fn.readfile(text_file))
      t.eq(true, vim.bo.modified)
    end)
    vim.ui.input, discovery.notebooks, marimo.attach = input, notebooks, attach
    api.nvim_set_current_buf(original)
    api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(file)
    vim.fn.delete(text_file)
    assert(ok, err)
  end,
}
