-- What is wrong with the cells, shown through vim.diagnostic.
--
-- Two kinds of finding reach the Frame, each placed in its cell's own
-- lines by the view:
--
--   * marimo's own. The host says what is wrong with the notebook as a
--     notebook: a name two cells define, cells that depend on each other.
--     No language server knows these.
--   * a language server's, by server.
--
-- On the notebook's buffer, where a cell is text and not a buffer, both
-- are shown, moved down to where the cell's source is. Each source has a
-- namespace of its own there. In a cell's buffer only marimo's are set
-- here: Neovim's client shows a server's there itself, under the server's
-- own namespace, where a code action looks for them.

local api = vim.api

local M = {}

M.ns = api.nvim_create_namespace("marimo")

--- The namespace a language server's findings are shown under, on the notebook.
---@param server string
---@return integer
function M.server_ns(server) return api.nvim_create_namespace("marimo.lsp." .. server) end

local severities = {
  error = vim.diagnostic.severity.ERROR,
  warning = vim.diagnostic.severity.WARN,
  information = vim.diagnostic.severity.INFO,
  hint = vim.diagnostic.severity.HINT,
}

---@param into vim.Diagnostic.Set[]
---@param found marimo.Diagnostic[]
---@param down integer Rows to move each one by.
local function place(into, found, down)
  for _, item in ipairs(found) do
    into[#into + 1] = {
      lnum = item.lnum + down,
      col = item.col,
      end_lnum = item.end_lnum + down,
      end_col = item.end_col,
      severity = severities[item.severity] or vim.diagnostic.severity.ERROR,
      message = item.message,
      source = item.source,
      code = item.code,
    }
  end
end

--- Make the notebook's buffer and its cells' buffers show a frame's diagnostics.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
function M.draw(nb, frame)
  ---@type table<integer, table<integer, vim.Diagnostic.Set[]>> By namespace, then buffer.
  local want = { [M.ns] = { [nb.buf] = {} } }
  for _, span in ipairs(frame.spans) do
    local view = frame.cells[span.id]
    place(want[M.ns][nb.buf], view.diagnostics, span.first - 1)
    local cell = nb.editors[span.id]
    if cell and api.nvim_buf_is_valid(cell.buf) then
      want[M.ns][cell.buf] = {}
      place(want[M.ns][cell.buf], view.diagnostics, 0)
    end
    for server, found in pairs(view.served) do
      local ns = M.server_ns(server)
      want[ns] = want[ns] or { [nb.buf] = {} }
      place(want[ns][nb.buf], found, span.first - 1)
    end
  end
  -- Setting diagnostics redraws them, so only what changed is set.
  for ns, buffers in pairs(want) do
    local shown = nb.diagnosed[ns] or {}
    nb.diagnosed[ns] = shown
    for buf, list in pairs(buffers) do
      if api.nvim_buf_is_valid(buf) and not vim.deep_equal(shown[buf], list) then
        vim.diagnostic.set(ns, buf, list)
        shown[buf] = list
      end
    end
  end
  -- Whatever is no longer said goes: of a server that has nothing left to
  -- say, and of a buffer that outlives its cell, as a draft of a cell
  -- removed on the host does.
  for ns, shown in pairs(nb.diagnosed) do
    for buf in pairs(shown) do
      if not (want[ns] and want[ns][buf]) then
        if api.nvim_buf_is_valid(buf) then vim.diagnostic.reset(ns, buf) end
        shown[buf] = nil
      end
    end
  end
end

return M
