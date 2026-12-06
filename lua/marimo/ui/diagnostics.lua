-- Publish marimo and language server diagnostics through vim.diagnostic.
--
-- Execution failures belong to notebook headers, beside their output.
-- Each source diagnostic has one location in a workspace picker. When a window in
-- the current tab shows the cell buffer, that buffer owns the diagnostic.
-- The notebook still draws a preview at the corresponding source line. For
-- all other cells, the notebook buffer owns the diagnostic.

local api = vim.api

local M = {}

M.ns = api.nvim_create_namespace("marimo")
local preview_ns = api.nvim_create_namespace("marimo.cell-preview")
local execution_ns = api.nvim_create_namespace("marimo.execution")
vim.diagnostic.config({ virtual_text = false, virtual_lines = false, underline = false }, execution_ns)

--- Return the notebook diagnostic namespace for a language server.
---@param server string
---@return integer
function M.server_ns(server) return api.nvim_create_namespace("marimo.lsp." .. server) end

local severities = {
  error = vim.diagnostic.severity.ERROR,
  warning = vim.diagnostic.severity.WARN,
  information = vim.diagnostic.severity.INFO,
  hint = vim.diagnostic.severity.HINT,
}

--- Show every diagnostic on the source line under the cursor. In the overview,
--- read from the cell buffer when it owns the diagnostics for this line.
---@param nb marimo.ui.Notebook
function M.open_line(nb)
  local buf = api.nvim_get_current_buf()
  local row = api.nvim_win_get_cursor(0)[1]
  if buf == nb.buf then
    local span = nb:at(row)
    if not span or row >= span.bottom then return end
    if row == span.header and #vim.diagnostic.get(buf, { namespace = execution_ns, lnum = row - 1 }) > 0 then
      return vim.diagnostic.open_float({ bufnr = buf, pos = row - 1, scope = "line" })
    end
    row = math.max(span.first, row)
    local cell = nb.editors[span.id]
    if cell and vim.fn.bufwinid(cell.buf) ~= -1 then
      buf, row = cell.buf, row - span.first + 1
    end
  end
  vim.diagnostic.open_float({ bufnr = buf, pos = row - 1, scope = "line" })
end

--- Update notebook and cell buffer diagnostics for the current tab.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
function M.draw(nb, frame)
  local visible_buffers = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do visible_buffers[api.nvim_win_get_buf(win)] = true end
  ---@type table<integer, table<integer, vim.Diagnostic[]>> By namespace, then buffer.
  local current = { [preview_ns] = { [nb.buf] = {} } }
  ---@param ns integer
  ---@param buf integer
  ---@param item marimo.Diagnostic
  ---@param row_offset integer Number of buffer lines before the cell's source.
  local function add(ns, buf, item, row_offset)
    current[ns] = current[ns] or {}
    local list = current[ns][buf] or {}
    current[ns][buf] = list
    list[#list + 1] = {
      bufnr = buf,
      namespace = ns,
      lnum = item.lnum + row_offset,
      col = item.col,
      end_lnum = item.end_lnum + row_offset,
      end_col = item.end_col,
      severity = severities[item.severity] or vim.diagnostic.severity.ERROR,
      message = item.message,
      source = item.source,
      code = item.code,
    }
  end
  for _, span in ipairs(frame.spans) do
    local view, row_offset = frame.cells[span.id], span.first - 1
    local cell = nb.editors[span.id]
    local visible = cell ~= nil and visible_buffers[cell.buf] == true
    if cell and nb.served and api.nvim_buf_is_valid(cell.buf) then
      nb.served.book:set_diagnostics_enabled(cell.buf, visible)
    end
    for _, item in ipairs(view.diagnostics) do
      if item.target == "header" then
        add(execution_ns, nb.buf, item, span.header - 1)
      else
        if visible then add(M.ns, cell.buf, item, 0) end
        add(visible and preview_ns or M.ns, nb.buf, item, row_offset)
      end
    end
    for server, diagnostics in pairs(view.served) do
      -- Code actions use the original report in the cell's LSP namespace.
      for _, item in ipairs(diagnostics) do
        add(visible and preview_ns or M.server_ns(server), nb.buf, item, row_offset)
      end
    end
  end
  for ns, buffers in pairs(current) do
    local previous = nb.diagnosed[ns] or {}
    for buf, list in pairs(buffers) do
      if api.nvim_buf_is_valid(buf) and not vim.deep_equal(previous[buf], list) then
        if ns == preview_ns then
          -- A preview has no stored diagnostics for Neovim to read on InsertLeave.
          vim.diagnostic.show(ns, buf, list, { update_in_insert = true })
        else
          vim.diagnostic.set(ns, buf, list)
        end
      end
    end
  end
  -- A draft buffer can outlive a cell removed from the notebook.
  for ns, buffers in pairs(nb.diagnosed) do
    for buf in pairs(buffers) do
      if not (current[ns] and current[ns][buf]) and api.nvim_buf_is_valid(buf) then vim.diagnostic.reset(ns, buf) end
    end
  end
  nb.diagnosed = current
end

return M
