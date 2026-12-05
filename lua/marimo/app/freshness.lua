-- What each cell's result is, and whether it still reflects the notebook.
--
-- Follows the host protocol's rules for a "current" result: the execution ran
-- this source, every variable it read still holds the revision it read, and
-- the executions that bound those variables are themselves current.

local M = {}

---@class marimo.CellResult
---@field state string "idle", "queued", "running", or how the last execution ended.
---@field reason? "not run"|"previous runtime"|"source changed"|"interrupted"|"inputs changed" Why the cell should run again.
---@field uninstantiated? "not run"|"previous runtime" The notebook's runtime has not produced a result for the cell.
---@field pending boolean Work for this cell is queued or running.
---@field execution? string The execution whose output is shown.
---@field outputs marimo.protocol.Media[] Console outputs, the final value, and any error, in display order.
---@field error? string
---@field failure? marimo.protocol.Error The error reported by the execution whose output is shown.
---@field input? marimo.protocol.Input A prompt the running code is waiting on.

local function later(a, b) return (a.created_at or "") > (b.created_at or "") end

--- Keep each media item intact and join adjacent console writes into one text output.
---@param logs marimo.protocol.Console[]
---@param final marimo.protocol.Output?
---@param message string?
---@return marimo.protocol.Media[]
local function cell_outputs(logs, final, message)
  table.sort(logs, function(a, b) return a.seq < b.seq end)
  local outputs, lines = {}, {}
  local function flush()
    if #lines > 0 then
      outputs[#outputs + 1] = { mimetype = "text/plain", data = table.concat(lines, "\n") }
      lines = {}
    end
  end
  for _, entry in ipairs(logs) do
    if entry.content.kind == "text" then
      lines[#lines + 1] = entry.content.text:gsub("\n$", "")
    else
      flush()
      outputs[#outputs + 1] = entry.content.media
    end
  end
  flush()
  if final then outputs[#outputs + 1] = final.media end
  if message then outputs[#outputs + 1] = { mimetype = "text/plain", data = message } end
  return outputs
end

---@param records marimo.Records
---@param retained? table<string, marimo.Retained> Each cell's last completed result, shown while the host holds none.
---@return table<string, marimo.CellResult>
function M.index(records, retained)
  local active, completed = {}, {} ---@type table<string, marimo.protocol.Execution>, table<string, marimo.protocol.Execution>
  local planned = {} ---@type table<string, table<string, true>>
  for _, execution in pairs(records.execution) do
    local id = execution.cell_id
    if id then
      if execution.run_id then
        planned[execution.run_id] = planned[execution.run_id] or {}
        planned[execution.run_id][id] = true
      end
      local state = execution.state
      if state.status ~= "completed" then
        if not active[id] or later(execution, active[id]) then active[id] = execution end
      elseif not (state.outcome.kind == "skipped" and state.outcome.reason == "superseded") then
        if not completed[id] or later(execution, completed[id]) then completed[id] = execution end
      end
    end
  end

  -- A queued run names its cells before the runtime plans their executions.
  local requested = {} ---@type table<string, true>
  for _, run in pairs(records.run) do
    if run.state.status ~= "completed" and run.origin.kind == "cells" then
      for _, id in ipairs(run.origin.cell_ids) do
        if not (planned[run.id] and planned[run.id][id]) then requested[id] = true end
      end
    end
  end

  local bindings = {} ---@type table<string, marimo.protocol.Variable[]>
  for _, variable in pairs(records.variable) do
    bindings[variable.name] = bindings[variable.name] or {}
    table.insert(bindings[variable.name], variable)
  end
  local output, console = {}, {}
  for _, item in pairs(records.output) do
    output[item.execution_id] = item
  end
  for _, item in pairs(records.console) do
    console[item.execution_id] = console[item.execution_id] or {}
    table.insert(console[item.execution_id], item)
  end

  for cell_id, kept in pairs(retained or {}) do
    if not completed[cell_id] then
      local id = kept.execution.id
      completed[cell_id] = kept.execution
      output[id] = output[id] or kept.output
      console[id] = console[id] or vim.tbl_values(kept.console)
    end
  end

  local prompts = {} ---@type table<string, marimo.protocol.Input> The earliest pending input, by execution.
  for _, input in pairs(records.input) do
    local earlier = prompts[input.execution_id]
    if input.status == "pending" and (not earlier or input.seq < earlier.seq) then prompts[input.execution_id] = input end
  end

  local memo, visiting = {}, {}
  ---@param execution marimo.protocol.Execution
  local function inputs_changed(execution)
    if memo[execution.id] ~= nil then return memo[execution.id] end
    if visiting[execution.id] then return false end
    visiting[execution.id] = true
    local changed = false
    for name, revision in pairs(execution.state.depends_on or {}) do
      if revision == false then
        -- The name was unbound when this ran. Any binding since changes it.
        for _, variable in ipairs(bindings[name] or {}) do
          local owner = records.execution[variable.execution_id]
          local ended = owner and (owner.state.completed_at or owner.state.started_at or "")
          if owner and (owner.runtime_id == execution.runtime_id or ended > (execution.state.completed_at or "~")) then
            changed = true
            break
          end
        end
      else
        local match
        for _, variable in ipairs(bindings[name] or {}) do
          if variable.revision.execution_id == revision.execution_id then
            match = variable
            break
          end
        end
        local owner = match and records.execution[match.execution_id]
        local owner_cell = owner and owner.cell_id and records.cell[owner.cell_id]
        -- A value bound by an outdated execution is itself outdated.
        local owner_edited = owner_cell ~= nil and owner_cell.code_fingerprint ~= owner.code_fingerprint
        changed = not owner or match.revision.update ~= revision.update or owner_edited or inputs_changed(owner)
      end
      if changed then break end
    end
    visiting[execution.id], memo[execution.id] = nil, changed
    return changed
  end

  local runtime_id = next(records.runtime)
  local results = {} ---@type table<string, marimo.CellResult>
  for id, cell in pairs(records.cell) do
    local running, last = active[id], completed[id]
    local pending = running ~= nil or requested[id] == true
    local state = running and running.state.status or (pending and "queued" or "idle") ---@type string
    if last and not pending then state = last.state.outcome.kind end
    -- Keep the previous result on screen until the new run shows something.
    local shown = running and (output[running.id] or console[running.id]) and running or last or running
    local outcome = shown and shown.state.outcome or {}
    local failure = outcome.error
    local message = failure and ((failure.name and failure.name .. ": " or "") .. failure.message) or outcome.message
    -- The order is that of marimo's own editor: a cell with source and no
    -- result from this runtime waits for its first run, whatever else holds.
    local uninstantiated
    if not last then
      uninstantiated = "not run"
    elseif runtime_id and last.runtime_id ~= runtime_id then
      uninstantiated = "previous runtime"
    end
    local reason
    if uninstantiated and (cell.code == nil or cell.code:find("%S")) then
      reason = uninstantiated
    elseif (running or last) and cell.code_fingerprint ~= (running or last).code_fingerprint then
      reason = "source changed"
    elseif state == "cancelled" then
      reason = "interrupted"
    elseif last and inputs_changed(last) then
      reason = "inputs changed"
    end
    results[id] = {
      state = state,
      reason = reason,
      uninstantiated = uninstantiated,
      pending = pending,
      execution = shown and shown.id,
      outputs = cell_outputs(shown and console[shown.id] or {}, shown and output[shown.id], message),
      error = message,
      failure = failure,
      input = running and prompts[running.id] or nil,
    }
  end
  return results
end

--- Why a cell should run again, or nil. Used by the frame, the stale list,
--- and the batch run so they always agree.
---
--- Source the host has not seen yet counts as the cell's source, so the
--- answer does not change when the host accepts it.
---@param result marimo.CellResult
---@param edits string? The cell's source as edited here, when the host does not have it yet.
---@return string?
function M.run_reason(result, edits)
  if result.pending then return nil end
  if not edits then return result.reason end
  if result.uninstantiated then return edits:find("%S") and result.uninstantiated or nil end
  return "edited"
end

return M
