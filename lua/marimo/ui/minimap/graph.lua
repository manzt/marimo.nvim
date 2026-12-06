-- Show the incoming and outgoing connections for each cell in notebook order.
local M = {}

---@class marimo.ui.MinimapRow
---@field before string Path and padding to the left of the node.
---@field node string Dot and short strokes drawn in the cell's color.
---@field after string Path and padding to the right of the node.
---@field is_graph_node boolean True if the cell defines a name or has an incoming or outgoing edge.

--- Lay out the overview with one centered node per cell.
---@param order string[] Cell IDs in display order.
---@param cells marimo.MinimapDependencies Pass an empty table while analysis is unavailable.
---@return marimo.ui.MinimapRow[] rows One row per ID in `order`.
function M.layout(order, cells)
  local row_by_id, defining_rows, parents, children = {}, {}, {}, {}
  for row, id in ipairs(order) do
    row_by_id[id], parents[row], children[row] = row, {}, {}
    for _, name in ipairs(cells[id] and cells[id].defs or {}) do
      defining_rows[name] = defining_rows[name] or {}
      table.insert(defining_rows[name], row)
    end
  end
  for row, id in ipairs(order) do
    local cell = cells[id] or {}
    if cell.parents then
      for _, parent in ipairs(cell.parents) do
        if row_by_id[parent] then parents[row][row_by_id[parent]] = true end
      end
    else
      -- Older hosts publish names but omit the parent IDs.
      for _, name in ipairs(cell.refs or {}) do
        for _, parent in ipairs(defining_rows[name] or {}) do
          parents[row][parent] = true
        end
      end
    end
    parents[row][row] = nil
    for parent in pairs(parents[row]) do children[parent][row] = true end
  end

  local rows = {}
  for row, id in ipairs(order) do
    local cell = cells[id] or {}
    local has_inputs, has_consumers = next(parents[row]) ~= nil, next(children[row]) ~= nil
    local is_graph_node = has_inputs or has_consumers or #(cell.defs or {}) > 0
    local node = is_graph_node and "●" or "·"
    rows[row] = {
      before = has_inputs and "" or " ",
      node = (has_inputs and "╶" or "") .. node .. (has_consumers and "╴" or ""),
      after = has_consumers and "" or " ",
      is_graph_node = is_graph_node,
    }
  end
  return rows
end

return M
