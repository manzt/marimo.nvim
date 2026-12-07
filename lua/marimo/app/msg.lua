-- Every message the notebook loop accepts.
--
-- A message says what happened, in the past tense, and its first word says
-- who caused it:
--
--   received_, lost_, gave_up_   the host or its connection
--   got_                         a request we made came back
--   opened_, changed_, paused_,  the user, in the editor
--   began_, stopped_, left_,
--   closed_
--   invoked_                     the user ran a command or its key
--   answered_                    the user responded to a prompt
--   diagnosed_, restarted_       a language server, or the editor's handling of them
--
-- A message never says what to do about it; that is `update`'s decision.
-- Every field is required. Build messages only with these constructors: the
-- type checker does not catch a table literal with a missing field.

local M = {}

-- The host ----------------------------------------------------------------

---@class marimo.Msg.ReceivedEvents The stream delivered events.
---@field type "received_events"
---@field events marimo.Event[]

---@param events marimo.Event[]
---@return marimo.Msg.ReceivedEvents
function M.received_events(events) return { type = "received_events", events = events } end

---@class marimo.Msg.LostConnection The stream dropped and is being retried.
---@field type "lost_connection"

---@return marimo.Msg.LostConnection
function M.lost_connection() return { type = "lost_connection" } end

---@class marimo.Msg.GaveUpReconnecting The stream could not be reopened.
---@field type "gave_up_reconnecting"
---@field reason string

---@param reason string
---@return marimo.Msg.GaveUpReconnecting
function M.gave_up_reconnecting(reason) return { type = "gave_up_reconnecting", reason = reason } end

---@class marimo.Msg.LostHost A host this Neovim started has exited.
---@field type "lost_host"
---@field code integer
---@field detail string The last line it wrote to stderr.

---@param code integer
---@param detail string
---@return marimo.Msg.LostHost
function M.lost_host(code, detail) return { type = "lost_host", code = code, detail = detail } end

-- Replies to requests -----------------------------------------------------

---@class marimo.Msg.GotEditReply The host answered an edit.
---@field type "got_edit_reply"
---@field result marimo.Result
---@field sent table<string, string> The source that was sent, by cell id.
---@field bases table<string, string> The etag each cell was sent against.

---@param result marimo.Result
---@param sent table<string, string>
---@param bases table<string, string>
---@return marimo.Msg.GotEditReply
function M.got_edit_reply(result, sent, bases) return { type = "got_edit_reply", result = result, sent = sent, bases = bases } end

---@class marimo.Msg.GotSaveReply The host answered a save.
---@field type "got_save_reply"
---@field result marimo.Result

---@param result marimo.Result
---@return marimo.Msg.GotSaveReply
function M.got_save_reply(result) return { type = "got_save_reply", result = result } end

---@class marimo.Msg.GotRunReply The host answered a request to run cells.
---@field type "got_run_reply"
---@field result marimo.Result
---@field run marimo.PendingRun
---@field generation integer

---@param result marimo.Result
---@param run marimo.PendingRun
---@param generation integer
---@return marimo.Msg.GotRunReply
function M.got_run_reply(result, run, generation) return { type = "got_run_reply", result = result, run = run, generation = generation } end

---@class marimo.Msg.GotEnvironmentReply The host answered a request to ask the kernel which Python it runs in. The answer itself comes on the stream.
---@field type "got_environment_reply"
---@field result marimo.Result
---@field runtime string

---@param result marimo.Result
---@param runtime string
---@return marimo.Msg.GotEnvironmentReply
function M.got_environment_reply(result, runtime) return { type = "got_environment_reply", result = result, runtime = runtime } end

---@class marimo.Msg.GotPythonLookup This machine was searched for the Python a kernel says it runs in.
---@field type "got_python_lookup"
---@field runtime string The kernel.
---@field hostname string This machine's name.
---@field exists boolean The kernel's `sys.prefix` is a path here.

---@param runtime string
---@param hostname string
---@param exists boolean
---@return marimo.Msg.GotPythonLookup
function M.got_python_lookup(runtime, hostname, exists) return { type = "got_python_lookup", runtime = runtime, hostname = hostname, exists = exists } end

---@class marimo.Msg.DiagnosedCell A language server said what it finds wrong with a cell. It says so of the whole cell each time.
---@field type "diagnosed_cell"
---@field server string
---@field cell string
---@field diagnostics table[] As the server sent them: LSP diagnostics.
---@field encoding string What their positions count in: "utf-8", "utf-16" or "utf-32".

---@param server string
---@param cell string
---@param diagnostics table[]
---@param encoding string
---@return marimo.Msg.DiagnosedCell
function M.diagnosed_cell(server, cell, diagnostics, encoding) return { type = "diagnosed_cell", server = server, cell = cell, diagnostics = diagnostics, encoding = encoding } end

---@class marimo.Msg.RestartedServers The notebook was taken off its language servers. Nothing they said of it stands.
---@field type "restarted_servers"

---@return marimo.Msg.RestartedServers
function M.restarted_servers() return { type = "restarted_servers" } end

---@class marimo.Msg.GotStartReply The host answered a request to start a runtime.
---@field type "got_start_reply"
---@field result marimo.Result
---@field generation integer

---@param result marimo.Result
---@param generation integer
---@return marimo.Msg.GotStartReply
function M.got_start_reply(result, generation) return { type = "got_start_reply", result = result, generation = generation } end

---@class marimo.Msg.GotRestructureReply The host answered a change to the notebook's cells.
---@field type "got_restructure_reply"
---@field result marimo.Result
---@field steps marimo.Step[] The change that was asked for.
---@field undo marimo.Step[] The steps that take it back.
---@field onto "undo"|"redo" The list `undo` was kept on.
---@field attempt integer Which try this was, from 1.

---@param result marimo.Result
---@param steps marimo.Step[]
---@param undo marimo.Step[]
---@param onto "undo"|"redo"
---@param attempt integer
---@return marimo.Msg.GotRestructureReply
function M.got_restructure_reply(result, steps, undo, onto, attempt)
  return { type = "got_restructure_reply", result = result, steps = steps, undo = undo, onto = onto, attempt = attempt }
end

---@class marimo.Msg.GotReply The host answered a request whose success needs no handling.
---@field type "got_reply"
---@field result marimo.Result

---@param result marimo.Result
---@return marimo.Msg.GotReply
function M.got_reply(result) return { type = "got_reply", result = result } end

-- The editor --------------------------------------------------------------

---@class marimo.Msg.OpenedEditor A cell got an editor buffer.
---@field type "opened_editor"
---@field id string

---@param id string
---@return marimo.Msg.OpenedEditor
function M.opened_editor(id) return { type = "opened_editor", id = id } end

---@class marimo.Msg.ChangedDraft A cell buffer's text changed.
---@field type "changed_draft"
---@field id string
---@field text string

---@param id string
---@param text string
---@return marimo.Msg.ChangedDraft
function M.changed_draft(id, text) return { type = "changed_draft", id = id, text = text } end

---@class marimo.Msg.PausedEditing The user stopped editing for a moment.
---@field type "paused_editing"

---@return marimo.Msg.PausedEditing
function M.paused_editing() return { type = "paused_editing" } end

---@class marimo.Msg.BeganTyping The user entered Insert mode in a cell.
---@field type "began_typing"
---@field id string

---@param id string
---@return marimo.Msg.BeganTyping
function M.began_typing(id) return { type = "began_typing", id = id } end

---@class marimo.Msg.StoppedTyping The user left Insert mode in a cell.
---@field type "stopped_typing"
---@field id string

---@param id string
---@return marimo.Msg.StoppedTyping
function M.stopped_typing(id) return { type = "stopped_typing", id = id } end

---@class marimo.Msg.LeftCell The user moved off a cell.
---@field type "left_cell"
---@field id string

---@param id string
---@return marimo.Msg.LeftCell
function M.left_cell(id) return { type = "left_cell", id = id } end

---@class marimo.Msg.ClosedLastWindow No window shows the notebook any more.
---@field type "closed_last_window"

---@return marimo.Msg.ClosedLastWindow
function M.closed_last_window() return { type = "closed_last_window" } end

-- Commands the user invoked -----------------------------------------------

---@class marimo.Msg.InvokedSave
---@field type "invoked_save"

---@return marimo.Msg.InvokedSave
function M.invoked_save() return { type = "invoked_save" } end

---@class marimo.Msg.InvokedRunCells
---@field type "invoked_run_cells"
---@field ids string[] In notebook order.
---@field advance boolean Move to the cell after the last one once the run is accepted.

---@param ids string[]
---@param advance boolean
---@return marimo.Msg.InvokedRunCells
function M.invoked_run_cells(ids, advance) return { type = "invoked_run_cells", ids = ids, advance = advance } end

---@class marimo.Msg.InvokedRunStale
---@field type "invoked_run_stale"

---@return marimo.Msg.InvokedRunStale
function M.invoked_run_stale() return { type = "invoked_run_stale" } end

---@class marimo.Msg.InvokedRunAll
---@field type "invoked_run_all"

---@return marimo.Msg.InvokedRunAll
function M.invoked_run_all() return { type = "invoked_run_all" } end

---@class marimo.Msg.InvokedStaleList
---@field type "invoked_stale_list"

---@return marimo.Msg.InvokedStaleList
function M.invoked_stale_list() return { type = "invoked_stale_list" } end

---@class marimo.Msg.InvokedInterrupt
---@field type "invoked_interrupt"

---@return marimo.Msg.InvokedInterrupt
function M.invoked_interrupt() return { type = "invoked_interrupt" } end

---@class marimo.Msg.InvokedCancel
---@field type "invoked_cancel"
---@field run_id? marimo.protocol.RunId The run shown for the selected cell when the command was invoked.

---@param run_id? marimo.protocol.RunId
---@return marimo.Msg.InvokedCancel
function M.invoked_cancel(run_id) return { type = "invoked_cancel", run_id = run_id } end

---@alias marimo.RuntimeOperation "runtime.start"|"runtime.restart"|"runtime.stop"

---@class marimo.Msg.InvokedRuntime The user requested a change to this notebook's runtime.
---@field type "invoked_runtime"
---@field op marimo.RuntimeOperation

---@param op marimo.RuntimeOperation
---@return marimo.Msg.InvokedRuntime
function M.invoked_runtime(op) return { type = "invoked_runtime", op = op } end

---@class marimo.Msg.InvokedInsert The user added cells: new ones, or pasted ones.
---@field type "invoked_insert"
---@field anchor string The cell they go beside; "" adds at the end.
---@field above boolean Above the anchor, not below it.
---@field cells { id: string, code: string }[] In order, each with an id made up for it.
---@field keep_selection? boolean Leave the cursor on its current cell when inserting blank cells.

---@param anchor string
---@param above boolean
---@param cells { id: string, code: string }[]
---@param keep_selection? boolean
---@return marimo.Msg.InvokedInsert
function M.invoked_insert(anchor, above, cells, keep_selection)
  return { type = "invoked_insert", anchor = anchor, above = above, cells = cells, keep_selection = keep_selection }
end

---@class marimo.Msg.InvokedRenameCell
---@field type "invoked_rename_cell"
---@field id string
---@field old_name string The name shown when the prompt opened.
---@field name string

---@param id string
---@param old_name string
---@param name string
---@return marimo.Msg.InvokedRenameCell
function M.invoked_rename_cell(id, old_name, name)
  return { type = "invoked_rename_cell", id = id, old_name = old_name, name = name }
end

---@class marimo.Msg.InvokedDuplicateCell
---@field type "invoked_duplicate_cell"
---@field id string
---@field new_id string

---@param id string
---@param new_id string
---@return marimo.Msg.InvokedDuplicateCell
function M.invoked_duplicate_cell(id, new_id) return { type = "invoked_duplicate_cell", id = id, new_id = new_id } end

---@class marimo.Msg.InvokedMoveCells
---@field type "invoked_move_cells"
---@field ids string[] Consecutive cells in notebook order.
---@field delta integer How many places down; negative is up.

---@param ids string[]
---@param delta integer
---@return marimo.Msg.InvokedMoveCells
function M.invoked_move_cells(ids, delta) return { type = "invoked_move_cells", ids = ids, delta = delta } end

---@class marimo.Msg.InvokedDeleteCells
---@field type "invoked_delete_cells"
---@field ids string[]

---@param ids string[]
---@return marimo.Msg.InvokedDeleteCells
function M.invoked_delete_cells(ids) return { type = "invoked_delete_cells", ids = ids } end

---@class marimo.Msg.InvokedUndo The user took back their last change to the notebook's cells.
---@field type "invoked_undo"

---@return marimo.Msg.InvokedUndo
function M.invoked_undo() return { type = "invoked_undo" } end

---@class marimo.Msg.InvokedRedo
---@field type "invoked_redo"

---@return marimo.Msg.InvokedRedo
function M.invoked_redo() return { type = "invoked_redo" } end

---@class marimo.Msg.InvokedVariables
---@field type "invoked_variables"

---@return marimo.Msg.InvokedVariables
function M.invoked_variables() return { type = "invoked_variables" } end

---@class marimo.Msg.InvokedDiff
---@field type "invoked_diff"
---@field id string

---@param id string
---@return marimo.Msg.InvokedDiff
function M.invoked_diff(id) return { type = "invoked_diff", id = id } end

---@class marimo.Msg.InvokedReload
---@field type "invoked_reload"
---@field id string
---@field force boolean Discard local edits.

---@param id string
---@param force boolean
---@return marimo.Msg.InvokedReload
function M.invoked_reload(id, force) return { type = "invoked_reload", id = id, force = force } end

---@class marimo.Msg.InvokedKeep The user chose their draft over the host's change.
---@field type "invoked_keep"
---@field id string The cell; "" means every cell in conflict.

---@param id string
---@return marimo.Msg.InvokedKeep
function M.invoked_keep(id) return { type = "invoked_keep", id = id } end

---@class marimo.Msg.InvokedOpen
---@field type "invoked_open"

---@return marimo.Msg.InvokedOpen
function M.invoked_open() return { type = "invoked_open" } end

---@class marimo.Msg.InvokedAttach The user opened a notebook that is already attached.
---@field type "invoked_attach"

---@return marimo.Msg.InvokedAttach
function M.invoked_attach() return { type = "invoked_attach" } end

---@class marimo.Msg.InvokedClose
---@field type "invoked_close"

---@return marimo.Msg.InvokedClose
function M.invoked_close() return { type = "invoked_close" } end

-- Prompts the user responded to -------------------------------------------

---@class marimo.Msg.AnsweredInput The user answered a prompt from running code.
---@field type "answered_input"
---@field input string The input's id.
---@field value string

---@param input string
---@param value string
---@return marimo.Msg.AnsweredInput
function M.answered_input(input, value) return { type = "answered_input", input = input, value = value } end

---@class marimo.Msg.AnsweredStartDecision The user answered or dismissed a prompt about starting the runtime.
---@field type "answered_start_decision"
---@field decision string
---@field option? string The selected option ID, or nil if the prompt was dismissed.
---@field generation integer

---@param decision string
---@param option string?
---@param generation integer
---@return marimo.Msg.AnsweredStartDecision
function M.answered_start_decision(decision, option, generation)
  return { type = "answered_start_decision", decision = decision, option = option, generation = generation }
end

---@alias marimo.Msg
---| marimo.Msg.ReceivedEvents
---| marimo.Msg.LostConnection
---| marimo.Msg.GaveUpReconnecting
---| marimo.Msg.LostHost
---| marimo.Msg.GotEditReply
---| marimo.Msg.GotSaveReply
---| marimo.Msg.GotRunReply
---| marimo.Msg.GotStartReply
---| marimo.Msg.GotRestructureReply
---| marimo.Msg.GotReply
---| marimo.Msg.OpenedEditor
---| marimo.Msg.ChangedDraft
---| marimo.Msg.PausedEditing
---| marimo.Msg.BeganTyping
---| marimo.Msg.StoppedTyping
---| marimo.Msg.LeftCell
---| marimo.Msg.ClosedLastWindow
---| marimo.Msg.InvokedSave
---| marimo.Msg.InvokedRunCells
---| marimo.Msg.InvokedRunStale
---| marimo.Msg.InvokedRunAll
---| marimo.Msg.InvokedStaleList
---| marimo.Msg.InvokedInterrupt
---| marimo.Msg.InvokedCancel
---| marimo.Msg.InvokedRuntime
---| marimo.Msg.InvokedInsert
---| marimo.Msg.InvokedDuplicateCell
---| marimo.Msg.InvokedRenameCell
---| marimo.Msg.InvokedMoveCells
---| marimo.Msg.InvokedDeleteCells
---| marimo.Msg.InvokedUndo
---| marimo.Msg.InvokedRedo
---| marimo.Msg.InvokedVariables
---| marimo.Msg.InvokedDiff
---| marimo.Msg.InvokedReload
---| marimo.Msg.InvokedKeep
---| marimo.Msg.InvokedOpen
---| marimo.Msg.InvokedAttach
---| marimo.Msg.InvokedClose
---| marimo.Msg.AnsweredInput
---| marimo.Msg.AnsweredStartDecision
---| marimo.Msg.GotEnvironmentReply
---| marimo.Msg.GotPythonLookup
---| marimo.Msg.DiagnosedCell
---| marimo.Msg.RestartedServers

return M
