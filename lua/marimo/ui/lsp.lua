-- Keep the language servers in sync with the notebook view and the kernel's Python.

local Msg = require("marimo.app.msg")
local config = require("marimo.config")
local layer = require("marimo.lib.notebook_lsp")
local uri = require("marimo.lib.uri")

local api = vim.api

local M = {}

---@class marimo.ui.Served The notebook as its language servers have it.
---@field book marimo.lsp.Book
---@field document marimo.lsp.Notebook As last given.
---@field python? { prefix: string, executable?: string } The kernel's Python the servers were started for.

--- Make the servers hold what a frame shows.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
function M.draw(nb, frame)
  local servers = config.options.language_servers
  if not servers then return end
  local document, python = frame.document, frame.python
  -- Some servers, including ty, read the interpreter setting only at startup.
  if nb.served and not vim.deep_equal(nb.served.python, python) then M.close(nb) end
  local served = nb.served
  if served then
    if not vim.deep_equal(served.document, document) then
      served.book:update(document)
      served.document = document
    end
    return
  end

  local file = nb.program.model.book
  local book = layer.open(document, {
    filetype = "python",
    path = file.file,
    root = file.root,
    server = function(name)
      local own = servers[name] or {}
      return {
        settings = python and own.python and own.python(python) or nil,
        address = own.fileless and nb.uri or nil,
      }
    end,
    on_diagnostics = function(server, cell, found, encoding)
      local id = uri.cell_id(nb.uri, cell)
      -- A tick later: a server may speak in the middle of a draw.
      vim.schedule(function()
        if id and nb.served == served then nb.program:dispatch(Msg.diagnosed_cell(server, id, found, encoding)) end
      end)
    end,
  })
  served = { book = book, document = document, python = python }
  nb.served = served
  for _, cell in pairs(nb.editors) do
    if api.nvim_buf_is_valid(cell.buf) then M.attach(nb, cell.buf) end
  end
end

--- Attach a cell buffer and publish its diagnostics there if it is visible
--- in the current tab. Hidden cells have their diagnostics on the notebook.
---@param nb marimo.ui.Notebook
---@param buf integer
function M.attach(nb, buf)
  if nb.served then nb.served.book:attach(buf, vim.fn.bufwinid(buf) ~= -1) end
end

--- Take the notebook off its servers.
---@param nb marimo.ui.Notebook
function M.close(nb)
  local served = nb.served
  if not served then return end
  nb.served = nil
  served.book:close()
  vim.schedule(function() nb.program:dispatch(Msg.restarted_servers()) end)
end

return M
