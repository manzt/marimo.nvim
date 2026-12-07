-- What the notebook should look like, as data.
--
-- `view` derives the notebook from the model. `ui/` compares each view with the
-- last one and changes only what differs, so nothing here touches a buffer.

local Model = require("marimo.app.model")
local execution = require("marimo.app.execution")
local freshness = require("marimo.app.freshness")
local minimap = require("marimo.app.minimap")
local text = require("marimo.lib.text")
local time = require("marimo.lib.time")
local uri = require("marimo.lib.uri")

local M = {}

---@class marimo.Diagnostic Something the host or a language server found wrong with a cell, placed in the cell's own source. Rows and byte columns from zero.
---@field lnum integer
---@field col integer
---@field end_lnum integer
---@field end_col integer
---@field severity "error"|"warning"|"information"|"hint"
---@field message string
---@field source string
---@field code? string|integer
---@field target? "header" Source locations are relative to the cell; a header belongs to the notebook.

---@class marimo.CellView
---@field name string The cell's name as reported by the host.
---@field running_since? number Start of the current execution in Unix seconds.
---@field pending_run_id? marimo.protocol.RunId Run shown as queued or running for this cell.
---@field elapsed? number Duration of the last completed execution in seconds.
---@field lines string[] Cell source.
---@field sign? { [1]: string, [2]: string } Gutter text and highlight.
---@field accent? "error"|"stale" The border accent for the displayed result.
---@field settling boolean That is news: the source or inputs changed, and a run may be about to replace the result.
---@field changed? table<integer, true> Set when another client changed the cell: the source lines that are new, by one-based number.
---@field outputs marimo.OutputPart[] Console, final value, and error in display order.
---@field editable boolean The cell can be opened for editing.
---@field input? marimo.protocol.Input A prompt the running code is waiting on.
---@field diagnostics marimo.Diagnostic[] Source findings and cell header diagnostics.
---@field served table<string, marimo.Diagnostic[]> What each language server finds wrong with it, by server.
---@field waiting? boolean The cell was asked to run and is waiting for a kernel.

---@class marimo.NotebookView
---@field order string[]
---@field minimap_dependencies? marimo.MinimapDependencies Cell dependencies for the displayed document revision.
---@field cells table<string, marimo.CellView>
---@field can_run boolean
---@field modified boolean
---@field status string What the notebook is doing, in a few words: its connection until it is live, then its kernel.
---@field kernel_status string Short statusline label for the host connection or the kernel.
---@field drafts table<string, { text: string, orphan: boolean, modified: boolean }> Text each editor buffer should hold.
---@field document marimo.lsp.Notebook The notebook as a language server should read it.
---@field python? { prefix: string, executable?: string } The Python the notebook's kernel runs in, when one is running, has said, and what it said is on this machine.

local signs = {
  stale = { "◌", "DiagnosticWarn" },
  ["not run"] = { "○", "Comment" },
  queued = { "…", "DiagnosticInfo" },
  running = { "…", "DiagnosticInfo" },
  conflict = { "!", "DiagnosticError" },
  interrupted = { "!", "DiagnosticWarn" },
}

local stale_reasons = { ["source changed"] = true, ["inputs changed"] = true, edited = true, ["previous runtime"] = true }

--- A position the host or a language server gives, as a row and a byte
--- column in the source as it is here. The host counts UTF-16 units, and a
--- server says what it counts. Either counted in the text it had, and the
--- text here may be a draft that has moved on, so the position is kept
--- inside it.
---@param source string[]
---@param position { line: integer, character: integer }
---@param encoding? string What `character` counts; UTF-16 units when not said.
---@param edits? marimo.Hunk[] Line edits since the report.
---@return integer row
---@return integer col
local function locate(source, position, encoding, edits)
  local row = edits and text.translate(position.line, edits) or position.line
  row = math.max(0, math.min(row, #source - 1))
  local line = source[row + 1]
  local ok, col = pcall(vim.str_byteindex, line, encoding or "utf-16", position.character, false)
  return row, ok and col or #line
end

local lsp_severities = { "error", "warning", "information", "hint" }

--- What each language server last said of a cell, placed in the cell's
--- source as it is here.
---@param model marimo.Model
---@param id string
---@param source string[]
---@return table<string, marimo.Diagnostic[]> by_server
local function served(model, id, source)
  local out = {}
  for server, cells in pairs(model.served) do
    local said = cells[id]
    if said then
      local list = {}
      for _, item in ipairs(said.items) do
        local lnum, col = locate(source, item.range.start, said.encoding)
        local end_lnum, end_col = locate(source, item.range["end"], said.encoding)
        list[#list + 1] = {
          lnum = lnum,
          col = col,
          end_lnum = end_lnum,
          end_col = end_col,
          severity = lsp_severities[item.severity] or "error",
          message = type(item.message) == "table" and item.message.value or item.message,
          source = item.source or server,
          code = item.code,
        }
      end
      out[server] = list
    end
  end
  return out
end

--- What the host found while analyzing or running a cell. A finding names the
--- other cells it involves, and those are added to its message, each as
--- the user can find it: by where it is in the notebook.
---@param model marimo.Model
---@param id string
---@param source string[]
---@param numbers table<string, integer> Each cell's place in the notebook.
---@param failure? marimo.protocol.Error
---@return marimo.Diagnostic[]
local function diagnose(model, id, source, numbers, failure)
  local found = model.analysis and model.analysis.cells[id]
  local out = {}
  --- The host writes a cell's id into what it says of a cell a finding
  --- involves ("Depends on vblA through p"). An id means nothing to the
  --- user, so a word that is one is replaced. Only there: an id can be
  --- any word, and the finding's own message is prose.
  local function readable(message)
    return (message:gsub("[%w_%-]+", function(word)
      if not numbers[word] then return nil end
      return word == id and "this cell" or ("cell " .. numbers[word])
    end))
  end
  ---@param item marimo.protocol.CellDiagnostic|marimo.protocol.Error
  ---@param message string
  ---@param range? marimo.protocol.Range
  ---@param edits? marimo.Hunk[]
  ---@return marimo.Diagnostic
  local function diagnostic(item, message, range, edits)
    local lnum, col, end_lnum, end_col = 0, 0, 0, 0 -- a finding about the whole cell sits at its start
    if range then
      lnum, col = locate(source, range.start, nil, edits)
      end_lnum, end_col = locate(source, range["end"], nil, edits)
      if lnum == end_lnum then end_col = math.max(col, end_col) end
    end
    local lines = { message }
    for _, other in ipairs(item.related or {}) do
      -- A finding lists itself among the cells it involves; that one is not said twice.
      local itself = other.cell_id == id and item.range ~= nil and vim.deep_equal(other.range, item.range)
      if not itself then
        local who = other.cell_id == id and "this cell" or numbers[other.cell_id] and ("cell " .. numbers[other.cell_id]) or other.cell_id
        lines[#lines + 1] = ("%s: %s"):format(who, readable(other.message))
      end
    end
    return {
      lnum = lnum,
      col = col,
      end_lnum = end_lnum,
      end_col = end_col,
      severity = item.severity,
      message = table.concat(lines, "\n"),
      source = item.source or "marimo",
      code = item.kind,
    }
  end
  local before = model.analyzed_source[id]
  local edits = before and before ~= table.concat(source, "\n") and text.hunks(text.lines(before), source) or nil
  for _, item in ipairs(found and found.diagnostics or {}) do
    -- Without the analyzed revision, the message still belongs to this cell.
    out[#out + 1] = diagnostic(item, item.message, before and item.range, edits)
    -- A graph error can also end an execution. Analysis has the definition ranges.
    if failure and item.kind == failure.kind and item.source == (failure.source or "marimo") and item.message == failure.message then failure = nil end
  end
  if failure then
    local item = diagnostic(failure, execution.message(failure))
    item.target = "header"
    out[#out + 1] = item
  end
  return out
end

--- The order a language server should read the cells in. A cell may use a
--- name that a cell below it defines, and a server reads a notebook from
--- the top, so each cell is put after the cells it depends on. Otherwise
--- the cells keep the order they are shown in: with no analysis, for a
--- cell the analysis does not know yet, and around a cycle.
---@param model marimo.Model
---@return string[]
local function reading_order(model)
  local order, analysis = model.doc.order, model.analysis
  if not analysis then return order end
  local place, placed, visiting, out = {}, {}, {}, {}
  for at, id in ipairs(order) do
    place[id] = at
  end
  local function put(id)
    if placed[id] or visiting[id] then return end
    visiting[id] = true
    local cell = analysis.cells[id]
    local parents = vim.tbl_filter(function(parent) return place[parent] ~= nil end, cell and cell.parents or {})
    table.sort(parents, function(a, b) return place[a] < place[b] end)
    for _, parent in ipairs(parents) do
      put(parent)
    end
    visiting[id], placed[id] = nil, true
    out[#out + 1] = id
  end
  for _, id in ipairs(order) do
    put(id)
  end
  return out
end

--- The notebook as a document for a language server: every cell's text as
--- it is here, in the order to read them. It is named for the notebook's
--- file where there is one, since a server finds a project by the path.
---@param model marimo.Model
---@return marimo.lsp.Notebook
local function document(model)
  local book = model.book
  local name = uri.notebook(book.host.key, book.id)
  local cells = {}
  for _, id in ipairs(reading_order(model)) do
    local cell, draft = model.records.cell[id], model.drafts[id]
    cells[#cells + 1] = { uri = uri.cell(name, id), language = "python", text = draft and draft.text or cell.code or "" }
  end
  return { uri = book.file and uri.from_fname(book.file) or name, type = "marimo-notebook", cells = cells }
end

local phases = {
  connecting = { "○ connecting", "… Connecting" },
  snapshot = { "○ syncing", "… Syncing" },
  reconnecting = { "○ reconnecting", "… Reconnecting" },
  closed = { "○ disconnected", "○ Disconnected" },
}

--- Describe the connection even before the first notebook snapshot is complete.
--- The detailed status includes startup progress and cell counts. The compact
--- label stays short enough to read beside the notebook name.
---@param model marimo.Model
---@param results? table<string, marimo.CellResult> Cell results from a complete frame.
---@return string status
---@return string kernel_status
function M.status(model, results)
  if model.phase ~= "live" or not results then
    local phase = phases[model.phase] or phases.snapshot
    return phase[1], phase[2]
  end
  if model.startup_message then return "○ " .. model.startup_message:lower(), "… Starting" end
  local kernel = Model.kernel(model)
  local state = kernel and kernel.state or {}
  if state.status == "starting" then return "○ starting kernel", "… Starting" end
  if state.status == "stopping" then return "○ stopping", "… Stopping" end
  if state.status == "ended" and state.outcome and state.outcome.kind == "failed" then return "! kernel failed", "! Kernel failed" end
  if not kernel or state.status ~= "ready" then return "○ no kernel", "○ No kernel" end
  local busy, running = 0, false
  for _, id in ipairs(model.doc.order) do
    local result = results[id]
    if result and result.pending then
      if result.input then return "… waiting for input", "? Waiting for input" end
      busy = busy + 1
      running = running or result.state == "running"
    end
  end
  -- Scratch code and work scheduled by the host can run without a cell.
  local queued = false
  for _, run in pairs(model.records.run) do
    if run.runtime_id == kernel.id then
      running = running or run.state.status == "running"
      queued = queued or run.state.status == "queued"
    end
  end
  if busy == 0 and not running and not queued then return "● ready", "● Ready" end
  local activity = running and "Running" or "Queued"
  local detail = "… " .. activity:lower()
  if busy > 0 then detail = detail .. (" %d %s"):format(busy, busy == 1 and "cell" or "cells") end
  return detail, "… " .. activity
end

---@param model marimo.Model
---@return marimo.NotebookView?
function M.view(model)
  local doc = model.doc
  if not doc then return nil end
  local results = freshness.index(model.records, model.retained)
  local frame = {
    order = doc.order,
    minimap_dependencies = minimap.dependencies(model),
    cells = {},
    drafts = {},
    can_run = model.ops["runtime.run"] == true,
    modified = Model.has_drafts(model) or (model.sync.unsaved and doc.etag ~= doc.saved_etag),
  }
  frame.status, frame.kernel_status = M.status(model, results)
  local can_edit = model.phase == "live" and model.ops["notebook.edit"] == true
  -- The cells of a run that waits for a kernel: asked to run, and not yet with the host.
  local waiting = {} ---@type table<string, true>
  if model.pending_run and model.pending_run.started then
    for _, id in ipairs(model.pending_run.cells) do
      waiting[id] = true
    end
  end
  local numbers = {} ---@type table<string, integer>
  for number, id in ipairs(doc.order) do
    numbers[id] = number
  end
  for _, id in ipairs(doc.order) do
    local cell, draft = model.records.cell[id], model.drafts[id]
    if not cell then return nil end -- the snapshot is still arriving
    local source = text.lines(draft and draft.text or cell.code or "")
    local result = results[id]
    local reason = freshness.run_reason(result, Model.edits(model, id))
    local state = result.state
    if draft and draft.conflict then
      state = "conflict"
    elseif cell.config.disabled then
      state = "disabled"
    elseif reason then
      state = stale_reasons[reason] and "stale" or reason
    end
    local failure = result.display.failure
    local latest = result.latest and result.latest.state
    local started = latest and time.parse(latest.started_at)
    local ended = latest and time.parse(latest.completed_at)
    local needs_run = reason ~= nil and not (cell.config.disabled and reason == "inputs changed")
    local accent = failure and "error" or needs_run and "stale" or nil
    frame.cells[id] = {
      name = cell.name,
      lines = source,
      running_since = model.phase == "live" and result.state == "running" and started or nil,
      pending_run_id = result.pending_run_id,
      elapsed = not result.pending and not waiting[id] and started and ended and ended >= started and ended - started or nil,
      sign = (not failure or result.pending or waiting[id]) and (waiting[id] and state ~= "conflict" and signs.queued or signs[state]) or nil,
      waiting = waiting[id],
      diagnostics = diagnose(model, id, source, numbers, failure),
      accent = accent,
      served = served(model, id, source),
      settling = state == "stale" and reason ~= "previous runtime",
      changed = model.changed[id] and text.added(text.lines(model.changed[id]), source) or nil,
      outputs = result.display.parts,
      editable = can_edit and cell.code ~= nil,
      input = result.input,
    }
  end
  frame.document = document(model)
  frame.python = Model.python(model)
  for id, draft in pairs(model.drafts) do
    frame.drafts[id] = {
      text = draft.text,
      orphan = draft.orphan,
      modified = Model.dirty(model, id) or (model.sync.unsaved and doc.etag ~= doc.saved_etag),
    }
  end
  return frame
end

return M
