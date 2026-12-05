local t = require("helpers")
local launch = require("marimo.launch")

return {
  ["edit writes a new notebook before it looks for a host"] = function()
    local api = vim.api
    local file = vim.fn.tempname() .. " 100%.md"
    local original = api.nvim_get_current_buf()
    local buf = api.nvim_create_buf(true, false)
    api.nvim_set_current_buf(buf)
    local input, current = vim.ui.input, launch.current
    local calls = 0
    launch.current = function()
      calls = calls + 1
      t.eq(vim.uv.fs_realpath(file), vim.uv.fs_realpath(api.nvim_buf_get_name(buf)))
      t.eq({ "# Notebook" }, vim.fn.readfile(file))
      t.eq(false, vim.bo[buf].modified)
    end
    local ok, err = pcall(function()
      api.nvim_buf_set_lines(buf, 0, -1, false, { "# Notebook" })
      vim.ui.input = function(_, reply) reply(nil) end
      require("marimo").edit()
      t.eq(0, calls)
      t.eq("", api.nvim_buf_get_name(buf))

      vim.ui.input = function(_, reply) reply(file) end
      vim.fn.writefile({ "existing notebook" }, file)
      require("marimo").edit()
      t.eq({ "existing notebook" }, vim.fn.readfile(file))
      t.eq(0, calls)
      t.eq("", api.nvim_buf_get_name(buf))

      vim.fn.delete(file)
      require("marimo").edit()
      t.eq(1, calls)

      vim.fn.delete(file)
      vim.ui.input = function() error("a named buffer already has a path") end
      require("marimo").edit()
      t.eq(2, calls)
    end)
    vim.ui.input, launch.current = input, current
    api.nvim_set_current_buf(original)
    api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(file)
    assert(ok, err)
  end,
}
