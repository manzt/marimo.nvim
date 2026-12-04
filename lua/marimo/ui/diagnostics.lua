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

---@param into vim.Diagnostic[]
---@param found marimo.Diagnostic[]
---@param down integer Rows to move each one by.
---@param buf integer
---@param ns integer
local function place(into, found, down, buf, ns)
  for _, item in ipairs(found) do
    into[#into + 1] = {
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

--- Make the notebook's buffer and its cells' buffers show a frame's diagnostics.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
function M.draw(nb, frame)
  local visible = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do visible[api.nvim_win_get_buf(win)] = true end
  ---@type table<integer, table<integer, vim.Diagnostic[]>> By namespace, then buffer.
  local want = { [M.ns] = { [nb.buf] = {} } }
  local copies = {} ---@type vim.Diagnostic[]
  for _, span in ipairs(frame.spans) do
    local view, down = frame.cells[span.id], span.first - 1
    local cell = nb.editors[span.id]
    local shown = cell and visible[cell.buf]
    if cell and nb.served and api.nvim_buf_is_valid(cell.buf) then
      nb.served.book:show_diagnostics(cell.buf, shown == true)
    end
    if shown then
      want[M.ns][cell.buf] = {}
      place(want[M.ns][cell.buf], view.diagnostics, 0, cell.buf, M.ns)
      place(copies, view.diagnostics, down, nb.buf, preview)
    else
      place(want[M.ns][nb.buf], view.diagnostics, down, nb.buf, M.ns)
    end
    for server, found in pairs(view.served) do
      if shown then
        -- The native LSP namespace owns the cell copy, including code-action data.
        place(copies, found, down, nb.buf, preview)
      else
        local ns = M.server_ns(server)
        want[ns] = want[ns] or { [nb.buf] = {} }
        place(want[ns][nb.buf], found, down, nb.buf, ns)
      end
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
  if not vim.deep_equal(nb.diagnostic_copies, copies) then
    -- An explicit list is display-only. Deferring it until InsertLeave would
    -- make Neovim read the (empty) saved list for this namespace instead.
    vim.diagnostic.show(preview, nb.buf, copies, { update_in_insert = true })
    nb.diagnostic_copies = copies
  end
end

return M
