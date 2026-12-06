-- Everything the plugin knows about one attached notebook.
--
-- Only `app/update.lua` and the reducers it calls write to a model.

local M = {}

---@class marimo.Draft The local text of a cell that has an editor buffer.
---@field base marimo.protocol.Cell The host's cell this draft was last reconciled with.
---@field text string
---@field conflict boolean The host changed the same lines; a person must choose.
---@field orphan boolean The host deleted the cell while the draft had edits.

---@class marimo.Sync Sending edits and saves to the host.
---@field state "idle"|"sending"|"blocked" Blocked: the host refused an edit for a reason no merge resolves.
---@field sending? table<string, string> Source sent in the edit that is in flight, by cell id.
---@field saving boolean A save is in flight.
---@field want_save boolean Save once the edit in flight is accepted.
---@field again boolean More edits are ready; send them once the edit in flight lands.
---@field unsaved boolean The host accepted an edit of ours that it has not saved.

---@class marimo.Records The host's records, by kind and then id.
---@field cell table<string, marimo.protocol.Cell>
---@field runtime table<string, marimo.protocol.Runtime>
---@field run table<string, marimo.protocol.Run>
---@field execution table<string, marimo.protocol.Execution>
---@field output table<string, marimo.protocol.Output>
---@field console table<string, marimo.protocol.Console>
---@field variable table<string, marimo.protocol.Variable>
---@field input table<string, marimo.protocol.Input>

---@class marimo.Retained A cell's last completed result, kept after the host lets it go.
---@field execution marimo.protocol.Execution
---@field output? marimo.protocol.Output
---@field console table<string, marimo.protocol.Console>

---@class marimo.Step One change to the notebook's cells. A list of them is made, and taken back, as one.
---@field kind "insert"|"remove"|"place"|"rename"
---@field id? string The cell to remove, place, or rename.
---@field old_name? string Name observed before a rename.
---@field name? string Name to give the cell.
---@field cell? marimo.protocol.CellInput The cell to insert.
---@field keep_selection? boolean Insert without selecting the new cell.
---@field after? string The cell an inserted or placed cell goes below; "" puts it first.

---@class marimo.PendingRun A run waiting on an edit or a runtime.
---@field cells string[]
---@field advance boolean
---@field started? boolean The runtime was asked to start for this run.
---@field runtime? string The runtime being waited for.

---@class marimo.Model
---@field book marimo.Book
---@field ops table<string, true> Operations the host permits on this notebook.
---@field live_edit boolean Send edits as they are made, not only on write or run.
---@field owns_host boolean This Neovim started the host.
---@field phase "connecting"|"snapshot"|"live"|"reconnecting"|"closed"
---@field doc? marimo.protocol.Document
---@field records marimo.Records
---@field retained table<string, marimo.Retained> Each cell's last completed result, by cell id.
---@field drafts table<string, marimo.Draft>
---@field session string Starts the key of every request this client makes; the host puts the key on the events a request causes.
---@field changed table<string, string> Cells another client changed that the user has not yet left, with the source each had before.
---@field typing? string The cell whose editor is in Insert mode. The host's changes to it wait.
---@field sync marimo.Sync
---@field jump? string A cell to select once the host publishes it.
---@field restructuring integer Changes to the notebook's cells the host has yet to answer.
---@field undo marimo.Step[][] What takes back each change the user made to the notebook's cells, latest last.
---@field redo marimo.Step[][] What makes again each change the user took back.
---@field analysis? marimo.protocol.Analysis What the host makes of the code: each cell's names, its dependencies and its diagnostics, for the revision it names. Nil on a host that does not publish it.
---@field analyzed_source table<string, string> Source at the reported document revision for cells with host diagnostics.
---@field language_servers boolean Cells are given to language servers, so the kernel is asked which Python it runs in.
---@field environment? marimo.Environment The Python a kernel runs in, once that kernel has been asked.
---@field python_notice? string Why the kernel's Python cannot be read from this machine, as the user was last told.
---@field served table<string, table<string, marimo.Served>> What each language server last said of each cell, by server and cell id.
---@field pending_run? marimo.PendingRun
---@field decisions table<string, string> Answers to host decisions, by decision id.

---@return marimo.Records
function M.records()
  return { cell = {}, runtime = {}, run = {}, execution = {}, output = {}, console = {}, variable = {}, input = {} }
end

---@param book marimo.Book
---@param opts { live_edit: boolean, language_servers: boolean, owns_host: boolean, decisions: table<string, string>, session: string }
---@return marimo.Model
function M.new(book, opts)
  local ops = {}
  for _, op in ipairs(book.operations) do
    ops[op] = true
  end
  return {
    book = book,
    ops = ops,
    live_edit = opts.live_edit,
    language_servers = opts.language_servers,
    served = {},
    analyzed_source = {},
    owns_host = opts.owns_host,
    decisions = vim.deepcopy(opts.decisions),
    phase = "connecting",
    records = M.records(),
    retained = {},
    drafts = {},
    session = opts.session,
    changed = {},
    restructuring = 0,
    undo = {},
    redo = {},
    sync = { state = "idle", saving = false, want_save = false, again = false, unsaved = false },
  }
end

--- The notebook's kernel: its latest runtime, whatever state that is in.
--- An ended one stays in the records until another is started.
---@param model marimo.Model
---@return marimo.protocol.Runtime?
function M.kernel(model)
  local latest
  for _, runtime in pairs(model.records.runtime) do
    if not latest or (runtime.created_at or "") > (latest.created_at or "") then latest = runtime end
  end
  return latest
end

--- A run can be waiting for a kernel before the host publishes its runtime.
---@param model marimo.Model
---@return string? message What the kernel is doing as it starts.
function M.starting(model)
  if model.phase ~= "live" then return nil end
  local kernel = M.kernel(model)
  local state = kernel and kernel.state or {}
  if state.status == "starting" then
    return type(state.message) == "string" and state.message ~= "" and state.message or "Starting kernel"
  end
  if model.pending_run and model.pending_run.started and state.status ~= "ready" then return "Starting kernel" end
end

---@class marimo.Environment
---@field runtime string The kernel that was asked.
---@field prefix? string Its `sys.prefix`, once it has answered.
---@field executable? string Its `sys.executable`.
---@field host? string The name of the machine it runs on.
---@field looking? boolean This machine is being searched for `prefix`.
---@field here? boolean `prefix` is a path on this machine, and the kernel runs on it. Nil until looked for.

---@class marimo.Served What a language server last said of a cell.
---@field encoding string What the positions count in.
---@field items table[] LSP diagnostics.

--- The Python the notebook's code runs in, where a language server on this
--- machine can read it: that of its kernel, when there is one ready that
--- has said, and what it said is here. A kernel may run on another machine
--- or in a container, where the same path is another directory or none.
--- A server reads the same packages from it that the code imports.
---@param model marimo.Model
---@return { prefix: string, executable?: string }?
function M.python(model)
  local kernel, known = M.kernel(model), model.environment
  if not kernel or not known or not known.here then return nil end
  if known.runtime ~= kernel.id or (kernel.state or {}).status ~= "ready" then return nil end
  return { prefix = known.prefix, executable = known.executable }
end

--- The cell `step` places from `id` in display order, clamped to the ends.
---@param model marimo.Model
---@param id string?
---@param step integer
---@return string?
function M.neighbor(model, id, step)
  local order = model.doc and model.doc.order or {}
  for index, cell_id in ipairs(order) do
    if cell_id == id then return order[math.max(1, math.min(#order, index + step))] end
  end
end

---@param model marimo.Model
---@param id string
---@return boolean
function M.dirty(model, id)
  local draft, cell = model.drafts[id], model.records.cell[id]
  if not draft then return false end
  if not cell or cell.code == nil then return draft.text ~= draft.base.code end
  return draft.text ~= cell.code
end

--- A cell's source as edited here, when the host does not have it yet.
---@param model marimo.Model
---@param id string
---@return string?
function M.edits(model, id) return M.dirty(model, id) and model.drafts[id].text or nil end

--- Whether any cell has edits the host has not accepted.
---@param model marimo.Model
---@return boolean
function M.has_drafts(model)
  for id, draft in pairs(model.drafts) do
    if not draft.orphan and M.dirty(model, id) then return true end
  end
  return false
end

--- Whether a change the host made to a cell is being held back because the
--- user is typing in it.
---@param model marimo.Model
---@param id string
---@return boolean
function M.waiting(model, id)
  local draft, cell = model.drafts[id], model.records.cell[id]
  if model.typing ~= id or not draft or not cell or cell.code == nil then return false end
  return cell.etag ~= draft.base.etag and cell.version >= draft.base.version and cell.code ~= draft.text
end

--- Whether a cell's edits can be sent now. A draft in conflict waits for the
--- user, and one behind the host waits to be merged; neither holds back
--- another cell.
---@param model marimo.Model
---@param id string
---@return boolean
function M.sendable(model, id)
  local draft = model.drafts[id]
  return draft ~= nil and not draft.orphan and not draft.conflict and M.dirty(model, id) and not M.waiting(model, id)
end

--- Whether any cell has edits that can be sent now.
---@param model marimo.Model
---@return boolean
function M.unsent(model)
  for id in pairs(model.drafts) do
    if M.sendable(model, id) then return true end
  end
  return false
end

--- How many cells have a draft the host's change conflicts with.
---@param model marimo.Model
---@return integer
function M.conflicts(model)
  local count = 0
  for _, draft in pairs(model.drafts) do
    if draft.conflict and not draft.orphan then count = count + 1 end
  end
  return count
end

--- Whether detaching now would lose work.
---@param model marimo.Model
---@return boolean
function M.unsaved(model)
  local sync, doc = model.sync, model.doc
  if sync.state == "sending" or sync.saving or M.has_drafts(model) then return true end
  return (sync.unsaved or model.owns_host) and doc ~= nil and doc.etag ~= doc.saved_etag
end

return M
