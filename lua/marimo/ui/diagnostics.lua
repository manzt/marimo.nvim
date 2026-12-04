-- marimo's own diagnostics, shown through vim.diagnostic.
--
-- The host says what is wrong with the notebook as a notebook: a name two
-- cells define, cells that depend on each other. No language server knows
-- these. The view puts each cell's on the Frame, in the cell's own lines;
-- here they go to the cell's buffer as they are, and to the notebook's
-- buffer moved down to where the cell's source is.

local api = vim.api

local M = {}

M.ns = api.nvim_create_namespace("marimo")

local severities = {
  error = vim.diagnostic.severity.ERROR,
  warning = vim.diagnostic.severity.WARN,
  information = vim.diagnostic.severity.INFO,
  hint = vim.diagnostic.severity.HINT,
}

---@param found marimo.Diagnostic[]
---@param down integer Rows to move each one by.
---@return vim.Diagnostic[]
local function placed(found, down)
  local out = {}
  for _, item in ipairs(found) do
    out[#out + 1] = {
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
  return out
end

--- Make the notebook's buffer and its cells' buffers show a frame's diagnostics.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
function M.draw(nb, frame)
  local want = { [nb.buf] = {} } ---@type table<integer, vim.Diagnostic[]>
  for _, span in ipairs(frame.spans) do
    local found = frame.cells[span.id].diagnostics
    vim.list_extend(want[nb.buf], placed(found, span.first - 1))
    local cell = nb.editors[span.id]
    if cell and api.nvim_buf_is_valid(cell.buf) then want[cell.buf] = placed(found, 0) end
  end
  -- Setting diagnostics redraws them, so only what changed is set.
  for buf, list in pairs(want) do
    if api.nvim_buf_is_valid(buf) and not vim.deep_equal(nb.diagnosed[buf], list) then
      vim.diagnostic.set(M.ns, buf, list)
      nb.diagnosed[buf] = list
    end
  end
  -- A buffer that outlives its cell, as a draft of a cell removed on the
  -- host does, keeps nothing the host said of that cell.
  for buf in pairs(nb.diagnosed) do
    if not want[buf] then
      if api.nvim_buf_is_valid(buf) then vim.diagnostic.reset(M.ns, buf) end
      nb.diagnosed[buf] = nil
    end
  end
end

return M
