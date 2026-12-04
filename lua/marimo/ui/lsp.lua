-- The user's language servers, in cells.
--
-- The view says what the notebook is as a document for a language server
-- (`Frame.document`): its cells, their text, and the order a server should
-- read them in. It also says which Python the kernel runs in, when a server
-- on this machine can read it (`Frame.python`). This keeps the notebook
-- open on the servers to match: it hands the layer that speaks LSP's
-- notebook model the document each time it changes, and each cell's buffer.
--
-- A server should read the packages the notebook's code imports, so each is
-- told the kernel's Python in its own setting (`language_servers` in the
-- config). ty reads the setting only when it starts, so when the Python
-- changes (a kernel starts, or another takes its place) the notebook is
-- closed and opened again, on servers started for that one.
--
-- What a server says of a cell goes to the loop as a message. The view
-- places it and `ui/diagnostics.lua` draws it on the notebook; in a cell's
-- own buffer Neovim's client shows it.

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
    if api.nvim_buf_is_valid(cell.buf) then served.book:attach(cell.buf) end
  end
end

--- Give a cell's buffer to the notebook's servers.
---@param nb marimo.ui.Notebook
---@param buf integer
function M.attach(nb, buf)
  if nb.served then nb.served.book:attach(buf) end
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
