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
-- A finding belongs to the cell buffer while a window shows it, otherwise
-- to the notebook. A second window of the notebook can still draw a copy
-- without adding a second location to Neovim's diagnostic lists.

local api = vim.api

local M = {}

M.ns = api.nvim_create_namespace("marimo")
local preview = api.nvim_create_namespace("marimo.cell-preview")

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

--- Make the notebook's buffer and its cells' buffers show a frame's diagnostics.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
function M.draw(nb, frame)
  local visible = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do visible[api.nvim_win_get_buf(win)] = true end
  ---@type table<integer, table<integer, vim.Diagnostic[]>> By namespace, then buffer.
  local want = { [preview] = { [nb.buf] = {} } }
  ---@param found marimo.Diagnostic[]
  local function place(ns, buf, found, down)
    want[ns] = want[ns] or {}
    local list = want[ns][buf] or {}
    want[ns][buf] = list
    for _, item in ipairs(found) do
      list[#list + 1] = {
        bufnr = buf,
        namespace = ns,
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
  for _, span in ipairs(frame.spans) do
    local view, down = frame.cells[span.id], span.first - 1
    local cell = nb.editors[span.id]
    local shown = cell and visible[cell.buf]
    if cell and nb.served and api.nvim_buf_is_valid(cell.buf) then
      nb.served.book:show_diagnostics(cell.buf, shown == true)
    end
    if shown then place(M.ns, cell.buf, view.diagnostics, 0) end
    place(shown and preview or M.ns, nb.buf, view.diagnostics, down)
    for server, found in pairs(view.served) do
      -- Neovim's LSP client already publishes on the visible cell buffer.
      place(shown and preview or M.server_ns(server), nb.buf, found, down)
    end
  end
  -- Setting diagnostics redraws them, so only what changed is set.
  for ns, buffers in pairs(want) do
    local shown = nb.diagnosed[ns] or {}
    for buf, list in pairs(buffers) do
      if api.nvim_buf_is_valid(buf) and not vim.deep_equal(shown[buf], list) then
        if ns == preview then
          -- A deferred display would read the empty saved list on InsertLeave.
          vim.diagnostic.show(ns, buf, list, { update_in_insert = true })
        else
          vim.diagnostic.set(ns, buf, list)
        end
      end
    end
  end
  -- Whatever is no longer said goes: of a server that has nothing left to
  -- say, and of a buffer that outlives its cell, as a draft of a cell
  -- removed on the host does.
  for ns, shown in pairs(nb.diagnosed) do
    for buf in pairs(shown) do
      if not (want[ns] and want[ns][buf]) and api.nvim_buf_is_valid(buf) then vim.diagnostic.reset(ns, buf) end
    end
  end
  nb.diagnosed = want
end

return M
