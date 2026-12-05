-- Fold the host's event stream into the model's copy of its records.
--
-- A record event replaces the record with the same id. A removal deletes it.
-- `reset` discards everything; `ready` ends a snapshot. Events of a kind this
-- client does not know are ignored, as the protocol requires.

local Model = require("marimo.app.model")

local M = {}

--- Keep a cell's last completed result.
---
--- When a cell runs again the host first removes its previous execution, with
--- its output, and only then publishes the new one. Showing exactly what the
--- host holds would blank the cell for that moment. So each cell's last
--- completed result is kept here, untouched by removals, until a newer
--- execution of the cell completes or the cell leaves the document.
---@param model marimo.Model
---@param kind string
---@param record table
local function retain(model, kind, record)
  local records = model.records
  if kind == "execution" then
    local state = record.state
    if not record.cell_id or not records.cell[record.cell_id] or state.status ~= "completed" then return end
    -- A superseded execution never ran; a newer one is on its way.
    if state.outcome.kind == "skipped" and state.outcome.reason == "superseded" then return end
    local kept = { execution = record, console = {} }
    for _, output in pairs(records.output) do
      if output.execution_id == record.id then kept.output = output end
    end
    for id, entry in pairs(records.console) do
      if entry.execution_id == record.id then kept.console[id] = entry end
    end
    model.retained[record.cell_id] = kept
  elseif kind == "output" or kind == "console" then
    local execution = records.execution[record.execution_id]
    local kept = execution and execution.cell_id and model.retained[execution.cell_id]
    if kept and kept.execution.id == record.execution_id then
      if kind == "output" then
        kept.output = record
      else
        kept.console[record.id] = record
      end
    end
  end
end

--- Note a cell whose source another client is changing, with the source it
--- had before. The host names the request behind each event, and ours all
--- start with this session's key.
---@param model marimo.Model
---@param cell marimo.protocol.Cell
---@param request_id string?
local function note_change(model, cell, request_id)
  if request_id and vim.startswith(request_id, model.session .. "-") then return end
  if model.sync.sending and model.sync.sending[cell.id] == cell.code then return end -- the edit in flight
  local before = model.records.cell[cell.id]
  if before then
    if before.code == cell.code or cell.version < before.version then return end
  elseif model.phase ~= "live" then
    return -- a snapshot: the cell is new to us, not newly made
  end
  if model.changed[cell.id] == nil then model.changed[cell.id] = before and before.code or "" end
end

--- Items that belong to an execution and go when it does.
local owned = { "output", "console", "variable", "input" }

--- What a kernel is asked, to learn which Python it runs in, and how its
--- answer is told from anything else written to a console.
M.environment_mark = "marimo.nvim:environment:"
M.environment_code = ([[import sys as _sys, json as _json, socket as _socket; print(%q + _json.dumps({"prefix": _sys.prefix, "executable": _sys.executable, "host": _socket.gethostname()}))]]):format(
  M.environment_mark
)

--- Take the kernel's answer from a console record, if this is it.
---@param model marimo.Model
---@param record marimo.protocol.Console
local function note_environment(model, record)
  local asked, content = model.environment, record.content
  if not asked or asked.prefix or type(content) ~= "table" or content.kind ~= "text" then return end
  local execution = model.records.execution[record.execution_id]
  if not execution or execution.cell_id or execution.runtime_id ~= asked.runtime then return end
  local at = content.text:find(M.environment_mark, 1, true)
  if not at then return end
  local line = content.text:sub(at + #M.environment_mark):match("^[^\n]*")
  local ok, said = pcall(vim.json.decode, line)
  if ok and type(said) == "table" and type(said.prefix) == "string" then
    asked.prefix, asked.executable = said.prefix, type(said.executable) == "string" and said.executable or nil
    asked.host = type(said.host) == "string" and said.host or nil
  end
end

---@param model marimo.Model
---@param event marimo.Event
local function apply(model, event)
  local name, data, records = event.name, event.data, model.records
  if name == "ready" then
    model.phase = "live"
  elseif name == "reset" then
    model.records, model.retained, model.doc, model.phase = Model.records(), {}, nil, "snapshot"
    model.changed, model.analysis, model.analyzed_source = {}, nil, {}
  elseif name == "document" then
    model.doc = data.document
  elseif name == "analysis" then
    model.analysis = data.analysis -- one to a notebook, replaced whole
    model.analyzed_source = {}
    -- A reconnect can replay an older report alongside the current document.
    if model.doc and model.doc.etag == data.analysis.document_etag then
      for id, report in pairs(data.analysis.cells) do
        local cell = records.cell[id]
        if cell and #report.diagnostics > 0 then model.analyzed_source[id] = cell.code end
      end
    end
  elseif name == "notebook.removed" then
    model.phase = "closed"
  elseif name == "notebook" then
    model.ops = {}
    for _, op in ipairs(data.notebook.operations) do
      model.ops[op] = true
    end
  elseif records[name] then
    local record = data[name]
    if name == "cell" then note_change(model, record, data.request_id) end
    if name == "console" then note_environment(model, record) end
    records[name][record.id] = record
    retain(model, name, record)
  else
    local kind = name:match("^(.+)%.removed$")
    if kind and records[kind] then
      records[kind][data.id] = nil
      if kind == "cell" then
        model.retained[data.id], model.changed[data.id] = nil, nil
      end
      if kind == "execution" then
        for _, item in ipairs(owned) do
          for id, record in pairs(records[item]) do
            if record.execution_id == data.id then records[item][id] = nil end
          end
        end
      end
    end
  end
end

---@param model marimo.Model
---@param events marimo.Event[]
function M.apply(model, events)
  if model.phase == "connecting" or model.phase == "reconnecting" then model.phase = "snapshot" end
  for _, event in ipairs(events) do
    if model.phase == "closed" then return end
    apply(model, event)
  end
end

--- The runtime a waiting run needs: the one it asked for, else any.
---@param model marimo.Model
---@param id string?
---@return marimo.protocol.Runtime?
function M.runtime(model, id)
  if id then return model.records.runtime[id] end
  local _, runtime = next(model.records.runtime)
  return runtime
end

return M
