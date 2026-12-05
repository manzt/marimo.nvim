-- What the notebook should look like, as data.
--
-- `view` derives a Frame from the model. `ui/` compares each Frame with the
-- last one and changes only what differs, so nothing here touches a buffer.

local Model = require("marimo.app.model")
local freshness = require("marimo.app.freshness")
local markdown = require("marimo.lib.markdown")
local media = require("marimo.lib.media")
local text = require("marimo.lib.text")
local uri = require("marimo.lib.uri")

local M = {}

---@class marimo.Span Where one cell sits in the notebook buffer. Rows are 1-based.
---@field id string
---@field header integer The row of the frame's top edge.
---@field first integer The first source row.
---@field bottom integer The row of the frame's bottom edge; output hangs below it.
---@field last integer The blank row that separates this cell from the next.
---@field lines string[] The cell's source.

---@class marimo.Diagnostic Something the host or a language server found wrong with a cell, placed in the cell's own source. Rows and byte columns from zero.
---@field lnum integer
---@field col integer
---@field end_lnum integer
---@field end_col integer
---@field severity "error"|"warning"|"information"|"hint"
---@field message string
---@field source string
---@field code? string|integer

---@class marimo.CellView
---@field sign? { [1]: string, [2]: string } Gutter text and highlight.
---@field needs_run boolean The cell should run again; its frame shows it, as the cell's border does in marimo's editor.
---@field settling boolean That is news: the source or inputs changed, and a run may be about to replace the result.
---@field changed? table<integer, true> Set when another client changed the cell: the source lines that are new, by one-based number.
---@field output marimo.Chunk[][] Rows shown under the cell.
---@field editable boolean The cell can be opened for editing.
---@field input? marimo.protocol.Input A prompt the running code is waiting on.
---@field diagnostics marimo.Diagnostic[] Findings from the host's analysis and the cell's execution.
---@field served table<string, marimo.Diagnostic[]> What each language server finds wrong with it, by server.
---@field waiting? string Why the cell has not started, when it was asked to run and the host has not taken the run yet.
---@field pictures marimo.Picture[] Images to place in the reserved output rows.

---@class marimo.Frame
---@field lines string[]
---@field spans marimo.Span[]
---@field by_id table<string, marimo.Span>
---@field cells table<string, marimo.CellView>
---@field can_run boolean
---@field modified boolean
---@field status string What the notebook is doing, in a few words: its connection until it is live, then its kernel.
---@field drafts table<string, { text: string, orphan: boolean, modified: boolean }> Text each editor buffer should hold.
---@field document marimo.lsp.Notebook The notebook as a language server should read it.
---@field python? { prefix: string, executable?: string } The Python the notebook's kernel runs in, when one is running, has said, and what it said is on this machine.

---@class marimo.ViewEnv What the view needs to know about the screen.
---@field width integer Display cells available for output.
---@field inline_images? boolean Whether the terminal can display images inline.

local signs = {
  stale = { "◌", "DiagnosticWarn" },
  ["not run"] = { "○", "Comment" },
  queued = { "…", "DiagnosticInfo" },
  running = { "…", "DiagnosticInfo" },
  failed = { "!", "DiagnosticError" },
  conflict = { "!", "DiagnosticError" },
  interrupted = { "!", "DiagnosticWarn" },
}

local stale_reasons = { ["source changed"] = true, ["inputs changed"] = true, edited = true, ["previous runtime"] = true }

M.plain_rows = 7

---@param shown marimo.Shown
---@param width integer
---@return marimo.Chunk[][]
local function output_rows(shown, width)
  if shown.text == "" then return shown.png and {} or { { { "  <empty>", "Comment" } } } end
  local rows = {}
  if shown.markdown then
    for _, chunks in ipairs(markdown.rows(shown.markdown, width)) do
      rows[#rows + 1] = vim.list_extend({ { "  ", "Normal" } }, chunks)
    end
  else
    for _, line in ipairs(text.lines(shown.text)) do
      if #rows == M.plain_rows then
        rows[#rows + 1] = { { "  …  :MarimoOutput", "Comment" } }
        break
      end
      rows[#rows + 1] = { { "  ", "Normal" }, { vim.fn.strcharpart(line, 0, 200), "Normal" } }
    end
  end
  if #rows == 0 then rows[1] = { { "  <empty>", "Comment" } } end
  return rows
end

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
---@param result marimo.CellResult
---@return marimo.Diagnostic[]
local function diagnose(model, id, source, numbers, result)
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
  local function add(item, message, range, edits)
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
    out[#out + 1] = {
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
  local failure = result.failure
  local before = model.analyzed_source[id]
  local edits = before and before ~= table.concat(source, "\n") and text.hunks(text.lines(before), source) or nil
  for _, item in ipairs(found and found.diagnostics or {}) do
    -- Without the analyzed revision, the message still belongs to this cell.
    add(item, item.message, before and item.range, edits)
    -- A graph error can also end an execution. Analysis has the definition ranges.
    if failure and item.kind == failure.kind and item.source == (failure.source or "marimo") and item.message == failure.message then failure = nil end
  end
  if failure then add(failure, result.error or failure.message, failure.range) end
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
  connecting = "○ connecting",
  snapshot = "○ syncing",
  reconnecting = "○ reconnecting",
  closed = "○ disconnected",
}

--- What a starting kernel is doing, as the host puts it ("Preparing the
--- environment", "Starting the kernel"), when the host says.
---@param model marimo.Model
---@return string?
local function progress(model)
  local kernel = Model.kernel(model)
  local state = kernel and kernel.state or {}
  local note = state.status == "starting" and state.message
  return type(note) == "string" and note ~= "" and note or nil
end

--- What the notebook is doing: its connection until it is live, then its
--- kernel, then how many cells that kernel has to run.
---@param model marimo.Model
---@param results table<string, marimo.CellResult>
---@return string
local function status(model, results)
  if model.phase ~= "live" then return phases[model.phase] end
  local kernel = Model.kernel(model)
  local state = kernel and kernel.state or {}
  local run = model.pending_run
  -- A kernel that was asked for is on its way before the host says so.
  if state.status == "starting" or (run and run.started and state.status ~= "ready") then
    return "○ " .. (progress(model) or "Starting"):lower()
  end
  if state.status == "stopping" then return "○ stopping" end
  if state.status == "ended" and state.outcome and state.outcome.kind == "failed" then return "! kernel failed" end
  if state.status ~= "ready" then return "○ no kernel" end
  local busy = 0
  for _, id in ipairs(model.doc.order) do
    local result = results[id]
    if result and (result.state == "running" or result.state == "queued") then busy = busy + 1 end
  end
  if busy == 0 then return "● ready" end
  return busy == 1 and "… running 1 cell" or ("… running %d cells"):format(busy)
end

---@param model marimo.Model
---@param env marimo.ViewEnv
---@return marimo.Frame?
function M.view(model, env)
  local doc = model.doc
  if not doc then return nil end
  local results = freshness.index(model.records, model.retained)
  local frame = {
    lines = {},
    spans = {},
    by_id = {},
    cells = {},
    drafts = {},
    can_run = model.ops["runtime.run"] == true,
    status = status(model, results),
    modified = Model.has_drafts(model) or (model.sync.unsaved and doc.etag ~= doc.saved_etag),
  }
  local lines = frame.lines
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
    local span = { id = id, header = #lines + 1, first = #lines + 2, lines = source }
    lines[#lines + 1] = ""
    vim.list_extend(lines, source)
    span.bottom = #lines + 1
    lines[#lines + 1] = ""
    lines[#lines + 1] = "" -- a gap before the next frame, and the anchor for an image
    span.last = #lines
    frame.spans[#frame.spans + 1], frame.by_id[id] = span, span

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
    local shown = media.render(result)
    local output = output_rows(shown, env.width)
    if result.input then
      local prompt = result.input.prompt ~= "" and result.input.prompt or "input"
      output[#output + 1] = { { "  ⌨ " .. prompt .. "  :MarimoInput", "DiagnosticInfo" } }
    end
    local pictures = {}
    if shown.png then
      local picture = media.picture(shown.png, env.width - 2, #output)
      if picture and env.inline_images then
        pictures[#pictures + 1] = picture
        for _ = 1, picture.rows do output[#output + 1] = { { "", "Normal" } } end
      else
        output[#output + 1] = { { "  ‹image›  :MarimoOpen", "Comment" } }
      end
    end
    frame.cells[id] = {
      sign = waiting[id] and state ~= "conflict" and signs.queued or signs[state],
      waiting = waiting[id] and (progress(model) or "waiting for kernel"):lower() or nil,
      diagnostics = diagnose(model, id, source, numbers, result),
      served = served(model, id, source),
      -- A disabled cell does not run when its inputs change.
      needs_run = reason ~= nil and not (cell.config.disabled and reason == "inputs changed"),
      settling = state == "stale" and reason ~= "previous runtime",
      changed = model.changed[id] and text.added(text.lines(model.changed[id]), source) or nil,
      output = output,
      pictures = pictures,
      editable = can_edit and cell.code ~= nil,
      input = result.input,
    }
  end
  lines[#lines + 1] = "" -- a cursor stop below all output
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
