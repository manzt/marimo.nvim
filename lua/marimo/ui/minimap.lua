-- Display one searchable row per cell in a right-hand split. The notebook
-- view supplies dependencies. The sidebar owns the graph mode and keeps its
-- cursor in sync with the window where the user is navigating.
local api = vim.api
local graph = require("marimo.ui.minimap.graph")
local uri = require("marimo.lib.uri")
local M = {}

local marks = api.nvim_create_namespace("marimo-minimap")
local accent, muted, err = "MarimoMinimapAccent", "MarimoMinimapMuted", "MarimoMinimapError"

---@class marimo.ui.Minimap
---@field buf integer Scratch buffer containing the searchable cell labels.
---@field win integer Sidebar window ID.
---@field source_win integer Notebook or cell window where the sidebar previews a selection.
---@field show_dependencies boolean Show the current cell's dependency graph. False selects the overview.
---@field order? string[] IDs currently displayed, in sidebar line order.
---@field dependencies? marimo.MinimapDependencies Dependencies used in the last drawing.
---@field selected_row? integer One-based row highlighted in the last drawing.
---@field compact? boolean Whether the last drawing used the narrow layout.
---@field labels? string[] Text currently in the buffer.
---@field errors? boolean[] Error state used to color each row.

-- A Markdown smart cell is a single mo.md call with one Python string.
-- Match the closing delimiter so a second call or expression stays Python.
local P, S, C = vim.lpeg.P, vim.lpeg.S, vim.lpeg.C
local space = S(" \t\r\n") ^ 0
local function quoted(delimiter)
  local char = #delimiter == 1 and (P(1) - S("\r\n")) or P(1)
  return P(delimiter) * C((P("\\") * P(1) + (char - P(delimiter))) ^ 0) * P(delimiter)
end
local r, f = S("rR"), S("fF")
local literal = (r * f ^ -1 + f * r ^ -1) ^ -1 * (quoted('"""') + quoted("'''") + quoted('"') + quoted("'"))
local markdown = space * P("mo.md") * space * P("(") * space
  * (literal + C(P(""))) * space * P(",") ^ -1 * space * P(")") * space * -P(1)

--- Use defined names as the label, or the first nonblank line of Markdown or source.
---@param cell marimo.CellView
---@param analysis? marimo.protocol.CellAnalysis
---@return string
local function cell_label(cell, analysis)
  if analysis and #analysis.defs > 0 then return table.concat(analysis.defs, ", ") end
  local source = table.concat(cell.lines, "\n")
  local body = markdown:match(source)
  local first = vim.trim((body or source):match("%S[^\r\n]*") or "(empty)")
  if body then return (first:gsub([=[\(["'])]=], "%1")) end
  return first
end

-- A cell opened in its own split still belongs to the notebook.
local function shows_notebook(nb, win)
  if not api.nvim_win_is_valid(win) then return false end
  local buf = api.nvim_win_get_buf(win)
  return buf == nb.buf or uri.cell_id(nb.uri, api.nvim_buf_get_name(buf)) ~= nil
end

---@param nb marimo.ui.Notebook
---@param sidebar marimo.ui.Minimap
local function close(nb, sidebar)
  nb.minimap = nil
  if api.nvim_get_current_win() == sidebar.win and api.nvim_win_is_valid(sidebar.source_win) then
    api.nvim_set_current_win(sidebar.source_win)
  end
  if api.nvim_buf_is_valid(sidebar.buf) then api.nvim_buf_delete(sidebar.buf, { force = true }) end
end

-- Wait for the window change to finish before closing the split. The user
-- may have opened a new sidebar by the time this callback runs.
local function check_source_window(nb, sidebar)
  vim.schedule(function()
    if nb.minimap == sidebar and (nb.program.stopped or not shows_notebook(nb, sidebar.source_win)) then
      close(nb, sidebar)
    end
  end)
end

--- Refresh an open sidebar from the notebook frame and the current cursor.
--- Labels are buffer text for / and n. Graph lines are virtual text so a
--- change of selection preserves search matches.
---@param nb marimo.ui.Notebook
function M.draw(nb)
  local sidebar, frame = nb.minimap, nb.frame
  if not sidebar or not api.nvim_win_is_valid(sidebar.win) or api.nvim_win_get_buf(sidebar.win) ~= sidebar.buf then return end
  if not shows_notebook(nb, sidebar.source_win) then return check_source_window(nb, sidebar) end
  local order = frame and frame.order or {}
  local dependencies = frame and frame.minimap_dependencies
  local current_win = api.nvim_get_current_win()
  local source_win = shows_notebook(nb, current_win) and current_win or sidebar.source_win
  local buf = api.nvim_win_get_buf(source_win)
  local cursor_row
  if buf == nb.buf then
    local _, index = nb:at(api.nvim_win_get_cursor(source_win)[1])
    cursor_row = index
  else
    cursor_row = vim.fn.index(order, uri.cell_id(nb.uri, api.nvim_buf_get_name(buf))) + 1
    if cursor_row == 0 then cursor_row = nil end
  end
  local selected_row = sidebar.show_dependencies and cursor_row or nil
  local cursor = api.nvim_win_get_cursor(sidebar.win)
  local labels, errors = {}, {}
  if frame then
    for i, id in ipairs(order) do
      local cell = frame.cells[id]
      labels[i] = cell_label(cell, dependencies and dependencies[id])
      errors[i] = cell.accent == "error" or vim.iter(cell.diagnostics):any(function(d) return d.severity == "error" end)
    end
  end
  local title = " Minimap"
  if #order == 0 then
    labels[1] = frame and "No cells" or "Connecting…"
  elseif not dependencies then
    title = title .. " · No analysis"
  end
  local wo = vim.wo[sidebar.win][0]
  if wo.winbar ~= title then wo.winbar = title end
  local labels_changed = not vim.deep_equal(labels, sidebar.labels)
  if labels_changed then
    vim.bo[sidebar.buf].modifiable = true
    api.nvim_buf_set_lines(sidebar.buf, 0, -1, false, labels)
    vim.bo[sidebar.buf].modifiable = false
    sidebar.labels = labels
  end
  if cursor_row and (labels_changed or cursor_row ~= cursor[1]) then
    local col = cursor_row == cursor[1] and cursor[2] or 0
    api.nvim_win_set_cursor(sidebar.win, { cursor_row, col })
  end
  local compact = api.nvim_win_get_width(sidebar.win) < 32
  -- Output can stream while the graph stays the same.
  if not labels_changed and sidebar.order == order and sidebar.selected_row == selected_row and sidebar.compact == compact
    and vim.deep_equal(sidebar.dependencies, dependencies) and vim.deep_equal(sidebar.errors, errors) then
    return
  end
  sidebar.compact = compact
  sidebar.order, sidebar.dependencies, sidebar.selected_row, sidebar.errors = order, dependencies, selected_row, errors
  api.nvim_buf_clear_namespace(sidebar.buf, marks, 0, -1)
  local graph_rows, names = graph.layout(order, dependencies or {}, selected_row, compact)
  local path_hl = not selected_row and muted or errors[selected_row] and err or accent
  for i, graph_row in ipairs(graph_rows) do
    local selected = i == selected_row
    local cell_hl = errors[i] and err or (selected or graph_row.direct_neighbor) and accent or muted
    local report = dependencies and dependencies[order[i]]
    local label_hl = errors[i] and err or not selected and muted or nil
    if not selected_row and not errors[i] then
      if graph_row.is_graph_node then cell_hl = "Normal" end
      if report and #report.defs > 0 then label_hl = "Normal" end
    end
    api.nvim_buf_set_extmark(sidebar.buf, marks, i - 1, 0, {
      virt_text = {
        { graph_row.before, path_hl },
        { graph_row.node, cell_hl },
        { graph_row.after .. " ", path_hl },
      },
      virt_text_pos = "inline",
      right_gravity = false,
      end_col = #labels[i],
      hl_group = label_hl,
      line_hl_group = selected and "MarimoMinimapSelected" or nil,
      priority = 0, -- individual definitions can carry the accent over this label
    })
    if graph_row.direct_neighbor and not errors[i] then
      local col = 0
      for _, name in ipairs(report and report.defs or {}) do
        if names[name] then
          api.nvim_buf_set_extmark(sidebar.buf, marks, i - 1, col, { end_col = col + #name, hl_group = accent, priority = 1 })
        end
        col = col + #name + 2 -- labels join definitions with ", "
      end
    end
  end
end

--- Toggle the notebook's sidebar in the current tab. Opening leaves the
--- cursor in its window. A notebook has one sidebar, even across tabs.
---@param nb marimo.ui.Notebook
function M.toggle(nb)
  local sidebar = nb.minimap
  if sidebar then
    local visible_here = vim.fn.win_id2win(sidebar.win) ~= 0 and api.nvim_win_get_buf(sidebar.win) == sidebar.buf
    close(nb, sidebar)
    if visible_here then return end
  end
  local current_win = api.nvim_get_current_win()
  local source_win = nb.float and nb.float.win == current_win and nb.float.parent or current_win
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modifiable = false
  vim.bo[buf].undolevels = -1
  api.nvim_buf_set_name(buf, nb.uri .. "/minimap")
  local width = math.max(1, math.min(40, math.floor(api.nvim_win_get_width(source_win) / 3)))
  local win = api.nvim_open_win(buf, false, { split = "right", win = source_win, width = width, style = "minimal" })
  sidebar = { buf = buf, win = win, source_win = source_win, show_dependencies = true }
  nb.minimap = sidebar
  local wo = vim.wo[win][0]
  wo.wrap, wo.cursorline, wo.foldenable, wo.winfixwidth = false, false, false, true
  wo.signcolumn, wo.statuscolumn = "no", ""
  wo.listchars = vim.fn.strdisplaywidth("…") == 1 and "tab:  ,extends:…,precedes:…" or "tab:  ,extends:>,precedes:<"
  wo.list = true
  wo.winhighlight = wo.winhighlight .. (wo.winhighlight ~= "" and "," or "") .. "NonText:MarimoMinimapMuted"
  local function preview()
    if api.nvim_get_current_win() ~= win or not shows_notebook(nb, source_win) then return end
    local span = nb.frame and nb.frame.spans[api.nvim_win_get_cursor(win)[1]]
    if span then
      if api.nvim_win_get_buf(source_win) ~= nb.buf then api.nvim_win_set_buf(source_win, nb.buf) end
      nb:select(span.id, source_win)
      nb:reveal(source_win, span)
    end
  end
  require("marimo.ui.keymaps").minimap(nb, buf, function()
    preview() -- a motion and f can arrive in the same input batch
    if api.nvim_win_is_valid(source_win) then api.nvim_set_current_win(source_win) end
  end, function()
    preview()
    sidebar.show_dependencies = not sidebar.show_dependencies
    M.draw(nb)
  end)
  local group = api.nvim_create_augroup("marimo-minimap-" .. buf, { clear = true })
  api.nvim_create_autocmd("CursorMoved", { group = group, buffer = buf, callback = preview })
  api.nvim_create_autocmd("WinEnter", { group = group, buffer = buf, callback = function()
    if nb.float and nb.float.parent == source_win then require("marimo.ui.editor").close(nb) end
  end })
  api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, { group = group, callback = function()
    local entered_win = api.nvim_get_current_win()
    if shows_notebook(nb, entered_win) then
      sidebar.show_dependencies = true
      M.draw(nb)
    elseif entered_win == source_win then
      check_source_window(nb, sidebar)
    end
  end })
  local function source_left() check_source_window(nb, sidebar) end
  api.nvim_create_autocmd("BufWipeout", { group = group, buffer = nb.buf, callback = source_left })
  api.nvim_create_autocmd("WinClosed", { group = group, pattern = tostring(source_win), callback = source_left })
  api.nvim_create_autocmd("BufWipeout", { group = group, buffer = buf, callback = function()
    if nb.minimap == sidebar then nb.minimap = nil end
    api.nvim_del_augroup_by_id(group)
  end })
  vim.bo[buf].filetype = "marimo-minimap"
  M.draw(nb)
end

return M
