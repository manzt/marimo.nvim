-- The visible result of one execution. The console and output can change
-- after completion, so project their current records together with the outcome.
local M = {}

---@class marimo.OutputPart
---@field kind "media"|"error"
---@field media marimo.protocol.Media
---@field name? string Exception class, when the host supplies one.

---@class marimo.ExecutionDisplay
---@field parts marimo.OutputPart[]
---@field failure? marimo.protocol.Error Present only for a failed outcome.

--- A superseded execution never ran. It cannot replace the result on screen.
---@param record? marimo.protocol.Execution
---@return marimo.protocol.ExecutionOutcome?
function M.outcome(record)
  if not record or record.state.status ~= "completed" then return end
  local outcome = record.state.outcome
  if outcome.kind == "skipped" and outcome.reason == "superseded" then return end
  return outcome
end

---@param failure marimo.protocol.Error
---@return string
function M.message(failure)
  if not failure.name or failure.name == "" then return failure.message end
  if failure.message == "" then return failure.name end
  return failure.name .. ": " .. failure.message
end

---@param execution? marimo.protocol.Execution
---@param console marimo.protocol.Console[]
---@param output? marimo.protocol.Output
---@return marimo.ExecutionDisplay
function M.display(execution, console, output)
  local outcome = M.outcome(execution)
  local failure = outcome and outcome.kind == "failed" and outcome.error or nil
  local parts = {} ---@type marimo.OutputPart[]
  local trace = failure and failure.traceback
  local error_part = failure and { kind = "error", media = trace or { mimetype = "text/plain", data = M.message(failure) }, name = failure.name }
  local plain_trace = trace and trace.mimetype == "text/plain" and trace.data:gsub("\n$", "") or nil
  local showed_trace = false

  --- A tagged console traceback can arrive before or after the failed outcome.
  --- Keep it at its console position. Only coalesce another copy of the same trace.
  local function append(item, stream)
    local tagged = item.mimetype == "application/vnd.marimo+traceback"
    local matches = stream == "stderr" and plain_trace and item.data:gsub("\n$", "") == plain_trace
      or stream == nil and trace and (tagged or item.mimetype == trace.mimetype) and item.data == trace.data
    if matches and error_part then
      if showed_trace then return end
      parts[#parts + 1] = error_part
      showed_trace = true
    else
      parts[#parts + 1] = { kind = tagged and "error" or "media", media = item }
    end
  end

  local ordered = vim.list_slice(console)
  table.sort(ordered, function(a, b) return a.seq < b.seq end)
  local stream, writes = nil, {}
  local function flush()
    if #writes > 0 then
      append({ mimetype = "text/plain", data = table.concat(writes) }, stream)
      writes = {}
    end
  end
  for _, entry in ipairs(ordered) do
    local content = entry.content
    if content.kind == "media" then
      flush()
      append(content.media)
    elseif content.stream == "stderr" and plain_trace and content.text:gsub("\n$", "") == plain_trace then
      flush()
      append(trace)
    else
      if content.stream ~= stream then flush() end
      stream = content.stream
      writes[#writes + 1] = content.text
    end
  end
  flush()
  if output and output.media then append(output.media) end

  if error_part and not showed_trace then
    parts[#parts + 1] = error_part
  elseif outcome and outcome.kind == "skipped" then
    parts[#parts + 1] = { kind = "media", media = { mimetype = "text/plain", data = outcome.message } }
  end
  return { parts = parts, failure = failure }
end

return M
