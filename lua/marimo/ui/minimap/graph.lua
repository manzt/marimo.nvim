-- Lay out one graph row per notebook cell. Direct inputs share a vertical
-- line on the left of the selection. Direct consumers share one on the right.
-- Columns are measured in characters from the start of the graph.
local M = {}

local function reachable(edges, selected_row)
  local seen, pending = { [selected_row] = true }, { selected_row }
  while #pending > 0 do
    for row in pairs(edges[table.remove(pending)]) do
      if not seen[row] then
        seen[row] = true
        pending[#pending + 1] = row
      end
    end
  end
  seen[selected_row] = nil
  return seen
end

-- Return a function that draws this branch one row at a time.
local function make_rail(selected_row, neighbors, column)
  local first, last = selected_row, selected_row
  for row in pairs(neighbors) do
    first, last = math.min(first, row), math.max(last, row)
  end
  return function(line, row, dot)
    if first == last or row < first or row > last then return end
    if row ~= selected_row and not neighbors[row] then
      line[column] = "│"
      return
    end
    local right = dot > column
    if row == first then line[column] = right and "╭" or "╮"
    elseif row == last then line[column] = right and "╰" or "╯"
    else line[column] = right and "├" or "┤" end
    for x = math.min(column, dot) + 1, math.max(column, dot) - 1 do line[x] = "─" end
  end
end

---@class marimo.ui.MinimapRow
---@field before string Path and padding to the left of the node.
---@field node string Dot and short strokes drawn in the cell's color.
---@field after string Path and padding to the right of the node.
---@field direct_neighbor boolean True for an immediate input or consumer of the selected cell.
---@field is_graph_node boolean True if the cell defines a name or has an incoming or outgoing edge.

--- Lay out the overview or the dependencies of one cell. A selected cell's
--- upstream and downstream cells shift left and right, including indirect
--- dependencies. Cells reachable in both directions stay in the middle.
---@param order string[] Cell IDs in display order.
---@param cells marimo.MinimapDependencies Pass an empty table while analysis is unavailable.
---@param selected_row? integer One-based index in `order`. Omit for the overview.
---@param compact? boolean Use shorter horizontal branches for a narrow split.
---@return marimo.ui.MinimapRow[] rows One row per ID in `order`.
---@return table<string, true> names Names to highlight in direct neighbors' labels.
function M.layout(order, cells, selected_row, compact)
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

  local upstream = selected_row and reachable(parents, selected_row) or {}
  local downstream = selected_row and reachable(children, selected_row) or {}
  local shift = compact and 3 or 4
  local center, width = shift + 2, 2 * shift + 3
  local draw_inputs = selected_row and make_rail(selected_row, parents[selected_row], 4)
  local draw_consumers = selected_row and make_rail(selected_row, children[selected_row], width - 3)
  local rows, names = {}, {}
  for row, id in ipairs(order) do
    local is_input = selected_row and parents[selected_row][row]
    local is_consumer = selected_row and children[selected_row][row]
    local cell = cells[id] or {}
    if row == selected_row or is_input then
      for _, name in ipairs(cell.refs or {}) do names[name] = true end
    end
    if is_consumer then
      for _, name in ipairs(cell.defs or {}) do names[name] = true end
    end
    local dot = center
    if upstream[row] and not downstream[row] then dot = center - shift end
    if downstream[row] and not upstream[row] then dot = center + shift end
    local line = {}
    for x = 1, width do line[x] = " " end
    if draw_inputs then draw_inputs(line, row, dot) end
    if draw_consumers then draw_consumers(line, row, dot) end

    local has_inputs, has_consumers = next(parents[row]) ~= nil, next(children[row]) ~= nil
    local is_graph_node = has_inputs or has_consumers or #(cell.defs or {}) > 0
    line[dot] = is_graph_node and "●" or "·"
    -- Short strokes show inputs or consumers on either side of the dot.
    -- A branch already drawn on that side carries the same information.
    local first, last = dot, dot
    if not selected_row or upstream[row] or downstream[row] then
      if has_inputs and line[dot - 1] == " " then
        first = dot - 1
        line[first] = "╶"
      end
      if has_consumers and line[dot + 1] == " " then
        last = dot + 1
        line[last] = "╴"
      end
    end
    rows[row] = {
      before = table.concat(line, "", 1, first - 1),
      node = table.concat(line, "", first, last),
      after = table.concat(line, "", last + 1, width),
      direct_neighbor = is_input or is_consumer or false,
      is_graph_node = is_graph_node,
    }
  end
  return rows, names
end

return M
