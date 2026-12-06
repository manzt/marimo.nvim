-- Derive the minimap's dependencies from host analysis and runtime types.
-- Execution, diagnostics, and language servers read the original analysis.
local Model = require("marimo.app.model")
local M = {}

---@alias marimo.MinimapDependencies table<string, marimo.protocol.CellAnalysis> Read-only cell reports keyed by cell ID.

-- A cell containing only plain imports, such as `import marimo as mo`,
-- defines modules even before it runs. A from-import needs a runtime type.
local function has_only_plain_imports(source)
  local imported = false
  for line in (source or ""):gmatch("[^\r\n]+") do
    line = vim.trim((line:gsub("#.*", "")))
    if line ~= "" then
      if not line:match("^import[ \t]+[%w_., \t]+$") then return false end
      imported = true
    end
  end
  return imported
end

--- Return dependencies for the current document revision. Hide known module
--- definitions such as `mo` and edges explained entirely by those names.
--- A cell that also supplies a value keeps its edge to the cell using it.
--- The result can share tables with the model. Callers must treat it as read-only.
---@param model marimo.Model
---@return marimo.MinimapDependencies? dependencies Nil until the host reports analysis for this revision.
function M.dependencies(model)
  local analysis, doc = model.analysis, model.doc
  if not doc or not analysis or analysis.document_etag ~= doc.etag then return end
  local cells, modules = analysis.cells, {}
  for id, report in pairs(cells) do
    local cell = model.records.cell[id]
    if cell and #report.defs > 0 and has_only_plain_imports(cell.code) then
      modules[id] = {}
      for _, name in ipairs(report.defs) do modules[id][name] = true end
    end
  end
  -- Runtime types apply to the source and kernel that produced them.
  local kernel = Model.kernel(model)
  for _, var in pairs(model.records.variable) do
    local execution = model.records.execution[var.execution_id]
    local cell = execution and execution.cell_id and model.records.cell[execution.cell_id]
    if cell and var.type and execution.code_fingerprint == cell.code_fingerprint
      and (not kernel or kernel.id == execution.runtime_id) then
      local id = cell.id
      if var.type == "module" then
        modules[id] = modules[id] or {}
        modules[id][var.name] = true
      elseif modules[id] then
        modules[id][var.name] = nil
      end
    end
  end
  if not next(modules) then return cells end

  local visible = {}
  for id, report in pairs(cells) do
    local defs, parents = report.defs, report.parents
    if modules[id] then
      defs = vim.tbl_filter(function(name) return not modules[id][name] end, defs)
    end
    if parents then
      parents = vim.tbl_filter(function(parent)
        if not modules[parent] or not cells[parent] then return true end
        local uses_module = false
        for _, name in ipairs(report.refs) do
          if modules[parent][name] then
            uses_module = true
          elseif vim.list_contains(cells[parent].defs, name) then
            return true -- the same cell also supplies a value
          end
        end
        return not uses_module -- keep explicit edges whose names the host omitted
      end, parents)
    end
    visible[id] = vim.tbl_extend("force", report, { defs = defs, parents = parents })
  end
  return visible
end

return M
