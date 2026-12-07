-- What each message means.
--
-- `update` changes the model and returns the commands to carry out. It is the
-- only writer of the model, and it calls nothing that touches the editor or
-- the network, so every decision here can be tested by calling it.
--
-- There is one handler per message in `app/msg.lua`, under the same name.

local Cmd = require("marimo.app.cmd")
local Model = require("marimo.app.model")
local Msg = require("marimo.app.msg")
local drafts = require("marimo.app.drafts")
local freshness = require("marimo.app.freshness")
local remote = require("marimo.app.remote")
local sync = require("marimo.app.sync")

local M = {}

---@type table<string, fun(model: marimo.Model, msg: table): marimo.Cmd[]>
local handlers = {}

--- The model for a notebook that was just attached, and what to do first.
---@param book marimo.Book
---@param opts { live_edit: boolean, language_servers: boolean, owns_host: boolean, decisions: table<string, string>, session: string }
---@return marimo.Model
---@return marimo.Cmd[]
function M.init(book, opts) return Model.new(book, opts), { Cmd.connect() } end

---@param model marimo.Model
---@return marimo.Cmd[]? refusal Commands to return instead, when the notebook cannot act.
local function not_ready(model)
  if model.phase ~= "live" or not model.doc then return { Cmd.notify("Waiting for the notebook") } end
end

---@param model marimo.Model
---@param op string
---@return marimo.Cmd[]? refusal
local function not_granted(model, op)
  if not model.ops[op] then return { Cmd.notify("Host has not granted " .. op, "error") } end
end

--- Ask the host to run cells, each only if it is still the version we hold.
---@param model marimo.Model
---@param run marimo.PendingRun
---@return marimo.Cmd[]
local function submit(model, run)
  local cells, cmds = {}, {}
  for _, id in ipairs(run.cells) do
    local cell, draft = model.records.cell[id], model.drafts[id]
    if draft and draft.conflict then
      -- The host does not hold what the user sees in this cell.
      cmds[1] = Cmd.notify("A cell in conflict with the host was not run; :MarimoDiff shows your draft", "error")
    elseif cell then
      cells[#cells + 1] = { id = id, etag = cell.etag }
    end
  end
  if #cells == 0 then return cmds end
  local generation = model.runtime_generation
  local function reply(result) return Msg.got_run_reply(result, run, generation) end
  cmds[#cmds + 1] = Cmd.request("runtime.run", reply, { body = { cells = cells } })
  return cmds
end

---@param model marimo.Model
---@return marimo.Cmd
local function start_runtime(model)
  local body = next(model.decisions) and { decisions = model.decisions } or vim.empty_dict()
  local generation = model.runtime_generation
  local function reply(result) return Msg.got_start_reply(result, generation) end
  return Cmd.request("runtime.start", reply, { body = body, timeout_ms = 120000 })
end

--- Act on the run that is waiting for a runtime: submit it once the runtime
--- is ready, or drop it if the runtime ended instead.
---@param model marimo.Model
---@return marimo.Cmd[]
local function resume_run(model)
  local run = model.pending_run
  if not (run and run.started and model.phase == "live") then return {} end
  local runtime = remote.runtime(model, run.runtime)
  local state = runtime and runtime.state or {}
  if state.status == "ready" then
    model.pending_run = nil
    return submit(model, { cells = run.cells, advance = run.advance, started = true })
  elseif state.status == "ended" then
    model.pending_run = nil
    local why = state.outcome.kind == "failed" and state.outcome.message or "it stopped"
    return { Cmd.notify("Runtime did not start: " .. why, "error") }
  end
  return {}
end

--- The enabled cells that should run, with why, in display order.
---@param model marimo.Model
---@param all boolean Include cells whose results are current.
---@return string[] ids
---@return { id: string, text: string }[] items
local function runnable(model, all)
  local results = freshness.index(model.records, model.retained)
  local ids, items = {}, {}
  for _, id in ipairs(model.doc.order) do
    local cell = model.records.cell[id]
    if cell and not cell.config.disabled then
      local reason = freshness.run_reason(results[id], Model.edits(model, id))
      if all or reason then
        ids[#ids + 1] = id
        items[#items + 1] = { id = id, text = (reason or "current") .. " · " .. ((cell.code or ""):match("[^\n]+") or id) }
      end
    end
  end
  return ids, items
end

--- Fold the host's cells into the drafts, and say what that did to them.
---@param model marimo.Model
---@param release? boolean Include the cell being typed in.
---@return marimo.Cmd[]
local function reconcile(model, release)
  local cmds = {}
  local orphaned, conflicted = drafts.reconcile(model, release)
  for _ in ipairs(orphaned) do
    cmds[#cmds + 1] = Cmd.notify("Cell removed on host; its draft is kept in a listed buffer", "warn")
  end
  if #conflicted > 0 then cmds[#cmds + 1] = Cmd.notify(sync.conflict_notice, "warn") end
  return cmds
end

--- Send edits as they are made, if the notebook does that.
---@param model marimo.Model
---@return marimo.Cmd[]
local function send_live(model)
  local state = model.sync
  if not model.live_edit or model.phase ~= "live" or not model.ops["notebook.edit"] then return {} end
  if not Model.unsent(model) then return {} end
  if state.state == "sending" then state.again = true end
  if state.state ~= "idle" then return {} end
  return sync.flush(model, false)
end

--- Run cells, after the host has accepted any local edits, so the run names
--- the versions the user sees.
---@param model marimo.Model
---@param run marimo.PendingRun
---@return marimo.Cmd[]
local function run_cells(model, run)
  local cmds = reconcile(model, true) -- an explicit run does not wait for Insert mode to end
  if not Model.unsent(model) then return vim.list_extend(cmds, submit(model, run)) end
  model.pending_run = run
  if model.sync.state == "blocked" then model.sync.state = "idle" end
  vim.list_extend(cmds, sync.flush(model, false))
  if model.sync.state ~= "sending" then model.pending_run = nil end
  return cmds
end

-- The host ------------------------------------------------------------------

--- Learn which Python the kernel runs in, for the language servers: ask a
--- kernel that is ready, once, and when it has answered, look for what it
--- named on this machine. The host has no word for it, so the kernel is
--- asked in code, and answers on its console (`remote.environment_code`).
---@param model marimo.Model
---@return marimo.Cmd[]
local function find_python(model)
  local kernel = Model.kernel(model)
  if not model.language_servers or not kernel or (kernel.state or {}).status ~= "ready" or not model.ops["runtime.execute"] then return {} end
  local known, runtime = model.environment, kernel.id
  if not known or known.runtime ~= runtime then
    model.environment = { runtime = runtime }
    return { Cmd.request("runtime.execute", function(result) return Msg.got_environment_reply(result, runtime) end, { body = { code = remote.environment_code } }) }
  end
  if known.prefix and known.here == nil and not known.looking then
    known.looking = true
    return { Cmd.locate(known.prefix, function(hostname, exists) return Msg.got_python_lookup(runtime, hostname, exists) end) }
  end
  return {}
end

function handlers.got_environment_reply() return {} end -- refused or not: the answer, if any, is on the stream

function handlers.got_python_lookup(model, msg)
  local known = model.environment
  if not known or known.runtime ~= msg.runtime or known.here ~= nil then return {} end
  local why
  if known.host and known.host ~= msg.hostname then
    why = ("The kernel runs on another machine (%s)"):format(known.host)
  elseif not msg.exists then
    why = ("The kernel's Python (%s) is not on this machine"):format(known.prefix)
  end
  known.looking, known.here = nil, why == nil
  if not why or model.python_notice == why then return {} end
  model.python_notice = why
  return { Cmd.notify(why .. "; language servers use the Python they find themselves") }
end

-- Language servers -------------------------------------------------------------

function handlers.diagnosed_cell(model, msg)
  local cells = model.served[msg.server] or {}
  model.served[msg.server] = cells
  cells[msg.cell] = #msg.diagnostics > 0 and { encoding = msg.encoding, items = msg.diagnostics } or nil
  return {}
end

function handlers.restarted_servers(model)
  model.served = {}
  return {}
end

function handlers.received_events(model, msg)
  if model.phase == "closed" then return {} end
  remote.apply(model, msg.events)
  if model.phase == "closed" then
    return { Cmd.disconnect(), Cmd.notify("The host removed this notebook", "warn") }
  end
  if not model.doc then return {} end
  local cmds = reconcile(model)
  if model.jump and vim.tbl_contains(model.doc.order, model.jump) then
    cmds[#cmds + 1] = Cmd.select(model.jump)
    model.jump = nil
  end
  vim.list_extend(cmds, find_python(model))
  return vim.list_extend(cmds, resume_run(model))
end

function handlers.lost_connection(model)
  if model.phase ~= "closed" then model.phase = "reconnecting" end
  return {}
end

function handlers.gave_up_reconnecting(model, msg)
  model.phase = "closed"
  return { Cmd.notify(msg.reason .. "; reopen with :Marimo", "error") }
end

function handlers.lost_host(_, msg)
  local detail = msg.detail ~= "" and " — " .. msg.detail or ""
  return { Cmd.notify(("The host this Neovim started exited (%d)%s"):format(msg.code, detail), "error") }
end

-- Replies to requests -------------------------------------------------------

function handlers.got_edit_reply(model, msg)
  local cmds = sync.got_edit_reply(model, msg)
  local run = model.pending_run
  if run and not run.started and model.sync.state == "idle" and not Model.unsent(model) then
    model.pending_run = nil
    vim.list_extend(cmds, submit(model, run))
  end
  return cmds
end

function handlers.got_save_reply(model, msg) return sync.got_save_reply(model, msg) end

function handlers.got_run_reply(model, msg)
  if msg.generation ~= model.runtime_generation then return {} end
  local result, run = msg.result, msg.run
  if result.ok then
    local record = result.data
    -- Show the run as queued before its first event arrives.
    if record.id and record.state and not model.records.run[record.id] then model.records.run[record.id] = record end
    local cmds = {}
    local last = run.cells[#run.cells]
    local target = run.advance and Model.neighbor(model, last, 1)
    if target and target ~= last then cmds[#cmds + 1] = Cmd.select(target, last) end
    if #run.cells > 1 then cmds[#cmds + 1] = Cmd.notify(("Submitted %d cells"):format(#run.cells)) end
    return cmds
  end
  local kind = (result.problem and result.problem.type or ""):match("([%w%-]+)$")
  if kind == "no-runtime" and model.ops["runtime.start"] and not run.started then
    model.pending_run = { cells = run.cells, advance = run.advance, started = true }
    return { start_runtime(model) }
  end
  return { Cmd.notify(result.message or "Run failed", "error") }
end

function handlers.got_start_reply(model, msg)
  if msg.generation ~= model.runtime_generation then return {} end
  local result = msg.result
  if result.ok then
    local runtime = result.data
    -- The stream can already have advanced past the start acknowledgement.
    local known = model.records.runtime[runtime.id]
    if not known or (known.state.status == "starting" and runtime.state.status == "ready") then
      model.records.runtime[runtime.id] = runtime
    end
    if model.pending_run then model.pending_run.runtime = runtime.id end
    return resume_run(model)
  end
  for _, decision in ipairs(result.problem and result.problem.decisions or {}) do
    if not model.decisions[decision.id] then
      local function reply(option) return Msg.answered_start_decision(decision.id, option, msg.generation) end
      return { Cmd.choose(decision.prompt, decision.options, reply) }
    end
  end
  model.pending_run = nil
  return { Cmd.notify(result.message or "Could not start a runtime", "error") }
end

function handlers.got_reply(_, msg)
  if msg.result.ok then return {} end
  return { Cmd.notify(msg.result.message or "Request failed", "error") }
end

-- The editor ----------------------------------------------------------------

function handlers.opened_editor(model, msg)
  drafts.ensure(model, msg.id)
  return {}
end

function handlers.changed_draft(model, msg)
  local draft = model.drafts[msg.id]
  if not draft or draft.text == msg.text then return {} end
  draft.text = msg.text
  if draft.conflict then drafts.reconcile(model) end -- typing may have resolved it
  return {}
end

function handlers.paused_editing(model) return send_live(model) end

function handlers.began_typing(model, msg)
  local cmds = {}
  if model.typing and model.typing ~= msg.id then cmds = handlers.stopped_typing(model, { id = model.typing }) end
  model.typing = msg.id
  return cmds
end

function handlers.stopped_typing(model, msg)
  if model.typing ~= msg.id then return {} end
  model.typing = nil
  -- What the host changed meanwhile is merged now, and what that leaves to send goes out.
  return vim.list_extend(reconcile(model), send_live(model))
end

function handlers.left_cell(model, msg)
  model.changed[msg.id] = nil -- the user has seen what another client changed
  return {}
end

function handlers.closed_last_window(model)
  -- Closing the last clean view detaches; a view with unsent work stays.
  return Model.unsaved(model) and {} or { Cmd.detach() }
end

-- Commands the user invoked -------------------------------------------------

function handlers.invoked_save(model)
  if model.sync.state == "blocked" then model.sync.state = "idle" end
  local cmds = reconcile(model, true) -- an explicit save does not wait for Insert mode to end
  vim.list_extend(cmds, sync.flush(model, true))
  local conflicts = Model.conflicts(model)
  if conflicts > 0 then
    local which = conflicts == 1 and "1 cell" or conflicts .. " cells"
    cmds[#cmds + 1] = Cmd.notify(which .. " in conflict with the host left out of the save; :w! keeps your draft", "error")
  end
  return cmds
end

function handlers.invoked_run_cells(model, msg)
  local refusal = not_ready(model) or not_granted(model, "runtime.run")
  if refusal then return refusal end
  if #msg.ids == 0 then return { Cmd.notify("Select a cell to run") } end
  return run_cells(model, { cells = msg.ids, advance = msg.advance })
end

function handlers.invoked_run_stale(model)
  local refusal = not_ready(model) or not_granted(model, "runtime.run")
  if refusal then return refusal end
  local ids = runnable(model, false)
  if #ids == 0 then return { Cmd.notify("No cells need running") } end
  return run_cells(model, { cells = ids, advance = false })
end

function handlers.invoked_run_all(model)
  local refusal = not_ready(model) or not_granted(model, "runtime.run")
  if refusal then return refusal end
  local ids = runnable(model, true)
  if #ids == 0 then return { Cmd.notify("No enabled cells") } end
  return run_cells(model, { cells = ids, advance = false })
end

function handlers.invoked_stale_list(model)
  local refusal = not_ready(model)
  if refusal then return refusal end
  local _, items = runnable(model, false)
  if #items == 0 then return { Cmd.notify("No cells need running") } end
  return { Cmd.list("marimo · Cells to run", items) }
end

function handlers.invoked_interrupt(model)
  return not_granted(model, "runtime.interrupt") or { Cmd.request("runtime.interrupt", Msg.got_reply) }
end

function handlers.invoked_cancel(model, msg)
  local refusal = not_ready(model) or not_granted(model, "runtime.cancel")
  if refusal then return refusal end
  if not msg.run_id then return { Cmd.notify("No queued or running work to cancel for this cell") } end
  return { Cmd.request("runtime.cancel", Msg.got_reply, { params = { run_id = msg.run_id } }) }
end

function handlers.invoked_runtime(model, msg)
  local refusal = not_ready(model) or not_granted(model, msg.op)
  if refusal then return refusal end
  if msg.op == "runtime.start" then return { start_runtime(model) } end
  model.pending_run = nil
  model.runtime_generation = model.runtime_generation + 1
  return { Cmd.request(msg.op, Msg.got_reply, { timeout_ms = 120000 }) }
end

-- The notebook's cells: adding, removing and moving them. Each change is a
-- list of steps, sent as one edit, and kept with the steps that undo it.

M.undo_depth = 100

---@param order string[]
---@param id string
---@return integer?
local function position(order, id)
  for index, cell_id in ipairs(order) do
    if cell_id == id then return index end
  end
end

--- Turn steps into the changes that carry them out, and the steps that take
--- them back. A step whose cell is no longer there, or already is, is left out.
---@param model marimo.Model
---@param steps marimo.Step[]
---@return table[] changes
---@return marimo.Step[] inverse
---@return string? refusal
local function plan(model, steps)
  local order = vim.deepcopy(model.doc.order)
  local unordered = vim.deepcopy(model.doc.order) -- what creating and deleting alone would leave
  local changes, inverse = {}, {}
  local function put(id, after)
    local at = after == "" and 0 or position(order, after) or #order
    table.insert(order, at + 1, id)
  end
  for _, step in ipairs(steps) do
    if step.kind == "insert" then
      if not position(order, step.cell.id) then
        changes[#changes + 1] = { kind = "create_cell", cell = step.cell }
        put(step.cell.id, step.after)
        unordered[#unordered + 1] = step.cell.id
        table.insert(inverse, 1, { kind = "remove", id = step.cell.id, keep_selection = step.keep_selection })
      end
    elseif step.kind == "rename" then
      local cell = model.records.cell[step.id]
      if not cell or cell.code == nil then return {}, {}, "The cell is no longer editable" end
      if cell.name ~= step.name then
        if cell.name ~= step.old_name then return {}, {}, "The cell name changed on the host" end
        if step.name ~= "_" and step.name ~= "__" and step.name ~= "" then
          for _, other in pairs(model.records.cell) do
            if other.name == step.name then return {}, {}, "A cell is already named " .. step.name end
          end
        end
        -- Only rename. A source draft stays local and rebases onto the new etag.
        changes[#changes + 1] = { kind = "replace_cell", base_etag = cell.etag,
          cell = { id = cell.id, name = step.name, code = cell.code, config = cell.config } }
        table.insert(inverse, 1, { kind = "rename", id = cell.id, old_name = step.name, name = cell.name })
      end
    else
      local cell, at = model.records.cell[step.id], position(order, step.id)
      if cell and at then
        local before = order[at - 1] or ""
        table.remove(order, at)
        if step.kind == "place" then
          put(step.id, step.after)
          table.insert(inverse, 1, { kind = "place", id = step.id, after = before })
        else
          -- What comes back is what the user saw, sent or not.
          local code = Model.edits(model, step.id) or cell.code or ""
          changes[#changes + 1] = { kind = "delete_cell", id = cell.id, base_etag = cell.etag }
          table.remove(unordered, position(unordered, step.id))
          table.insert(inverse, 1, {
            kind = "insert",
            cell = { id = cell.id, code = code, name = cell.name, config = cell.config },
            after = before,
            keep_selection = step.keep_selection,
          })
        end
      end
    end
  end
  if not vim.deep_equal(order, unordered) then
    changes[#changes + 1] = { kind = "set_order", base_etag = model.doc.order_etag, order = order }
  end
  return changes, inverse
end

--- Carry out steps, and keep what takes them back on the undo or redo list.
---@param model marimo.Model
---@param steps marimo.Step[]
---@param onto "undo"|"redo"
---@param attempt? integer
---@return marimo.Cmd[]? cmds Nil when the steps change nothing.
local function perform(model, steps, onto, attempt)
  local changes, inverse, refusal = plan(model, steps)
  if refusal then return { Cmd.notify(refusal, "warn") } end
  if #changes == 0 then return nil end
  for _, step in ipairs(inverse) do
    -- The draft of a cell the user removes goes with it; undo holds its text.
    if step.kind == "insert" then model.drafts[step.cell.id] = nil end
  end
  for _, step in ipairs(steps) do
    if step.kind == "insert" and not step.keep_selection and not model.jump then model.jump = step.cell.id end
  end
  local list = model[onto]
  list[#list + 1] = inverse
  if #list > M.undo_depth then table.remove(list, 1) end
  model.restructuring = model.restructuring + 1
  local function reply(result) return Msg.got_restructure_reply(result, steps, inverse, onto, attempt or 1) end
  return { Cmd.request("notebook.edit", reply, { body = { changes = changes } }) }
end

--- A change the user made directly, as opposed to by undo or redo.
---@param model marimo.Model
---@param steps marimo.Step[]
---@return marimo.Cmd[]
local function restructure(model, steps)
  local refusal = not_ready(model) or not_granted(model, "notebook.edit")
  if refusal then return refusal end
  model.jump = nil
  local cmds = perform(model, steps, "undo")
  if cmds and cmds[1].type == "request" then model.redo = {} end
  return cmds or {}
end

--- Take back the latest change on one list, keeping its opposite on the other.
---@param model marimo.Model
---@param from "undo"|"redo"
---@return marimo.Cmd[]
local function step_back(model, from)
  local refusal = not_ready(model) or not_granted(model, "notebook.edit")
  if refusal then return refusal end
  model.jump = nil
  local list = model[from]
  while #list > 0 do
    local cmds = perform(model, table.remove(list), from == "undo" and "redo" or "undo")
    if cmds then return cmds end -- else another client already changed those cells
  end
  return { Cmd.notify(from == "undo" and "No cell change to undo" or "No cell change to redo") }
end

function handlers.got_restructure_reply(model, msg)
  model.restructuring = math.max(0, model.restructuring - 1)
  if msg.result.ok then
    local doc = msg.result.data.document
    if doc and (not model.doc or doc.version >= model.doc.version) then model.doc = doc end
    model.sync.unsaved = model.doc ~= nil and model.doc.etag ~= model.doc.saved_etag -- ours to save, like an edit
    return {}
  end
  -- It did not happen: forget how to undo it, and give back the drafts of
  -- the cells it was to remove.
  for _, list in ipairs({ model.undo, model.redo }) do
    for index = #list, 1, -1 do
      if list[index] == msg.undo then table.remove(list, index) end
    end
  end
  for _, step in ipairs(msg.undo) do
    local cell = step.kind == "insert" and model.records.cell[step.cell.id]
    if cell and cell.code ~= nil and cell.code ~= step.cell.code then
      model.drafts[cell.id] = { base = cell, text = step.cell.code, conflict = false, orphan = false }
    end
  end
  model.jump = nil
  -- Another client changed the document first. The refusal says how it is
  -- now, so the same change is worked out against that, once.
  local problem = msg.result.problem or {}
  if problem.document and msg.attempt < 2 then
    if not model.doc or problem.document.version >= model.doc.version then model.doc = problem.document end
    if problem.cell then model.records.cell[problem.cell.id] = problem.cell end
    -- Nothing left to do means another client had already made the change.
    return perform(model, msg.steps, msg.onto, msg.attempt + 1) or {}
  end
  return { Cmd.notify(msg.result.message or "The notebook's cells could not be changed", "error") }
end

function handlers.invoked_insert(model, msg)
  local order = model.doc and model.doc.order or {}
  local at = position(order, msg.anchor)
  local after = order[#order] or ""
  if at then after = msg.above and (order[at - 1] or "") or msg.anchor end
  local steps = {}
  for _, cell in ipairs(msg.cells) do
    steps[#steps + 1] = { kind = "insert", cell = cell, after = after, keep_selection = msg.keep_selection }
    after = cell.id
  end
  return restructure(model, steps)
end

-- Marimo serializes a named cell as a Python function in the notebook file.
local reserved_names = vim.split(
  "False None True and as assert async await break class continue def del elif else except finally for from global "
  .. "if import in is lambda nonlocal not or pass raise return try while with yield app marimo setup", " ")

function handlers.invoked_rename_cell(model, msg)
  if msg.id == "setup" then return { Cmd.notify("The setup cell has a fixed name", "warn") } end
  if not msg.name:match("^[A-Za-z_][A-Za-z0-9_]*$") or vim.list_contains(reserved_names, msg.name) then
    return { Cmd.notify("Choose a Python cell name such as load_data, or _ for an unnamed cell", "warn") }
  end
  return restructure(model, { { kind = "rename", id = msg.id, old_name = msg.old_name, name = msg.name } })
end

function handlers.invoked_duplicate_cell(model, msg)
  local cell = model.records.cell[msg.id]
  if not cell or cell.code == nil then return {} end
  local copy = { id = msg.new_id, code = Model.edits(model, msg.id) or cell.code, config = cell.config }
  return restructure(model, { { kind = "insert", cell = copy, after = msg.id } })
end

function handlers.invoked_move_cells(model, msg)
  local order = model.doc and model.doc.order or {}
  local ids = msg.ids
  local first = position(order, ids[1])
  if not first then return {} end
  local target = math.max(1, math.min(#order - #ids + 1, first + msg.delta))
  if target == first then return {} end
  -- When moving down, the destination follows the last row the block crosses.
  local after = order[target > first and target + #ids - 1 or target - 1] or ""
  local steps = {}
  for offset, id in ipairs(ids) do
    if order[first + offset - 1] ~= id then return {} end -- The host reordered the selection.
    steps[#steps + 1] = { kind = "place", id = id, after = after }
    after = id
  end
  return restructure(model, steps)
end

function handlers.invoked_delete_cells(model, msg)
  local steps = {}
  for _, id in ipairs(msg.ids) do
    if model.sync.sending and model.sync.sending[id] then return { Cmd.notify("That cell is being sent to the host; try again") } end
    steps[#steps + 1] = { kind = "remove", id = id }
  end
  return restructure(model, steps)
end

function handlers.invoked_undo(model) return step_back(model, "undo") end

function handlers.invoked_redo(model) return step_back(model, "redo") end

function handlers.invoked_variables(model)
  local lines = {}
  for _, variable in pairs(model.records.variable) do
    lines[#lines + 1] = ("%s   %s   %s"):format(variable.name, variable.type or "", variable.preview or "")
  end
  table.sort(lines)
  return { Cmd.show("Variables", #lines > 0 and table.concat(lines, "\n") or "No bound variables") }
end

function handlers.invoked_diff(model, msg)
  local cell = model.records.cell[msg.id]
  if not cell or cell.code == nil then return { Cmd.notify("Host source unavailable") } end
  local draft = model.drafts[cell.id]
  local diff = vim.text.diff(cell.code .. "\n", (draft and draft.text or cell.code) .. "\n", { result_type = "unified" })
  return { Cmd.show("Host → local cell", diff ~= "" and diff --[[@as string]] or "No source differences") }
end

function handlers.invoked_reload(model, msg)
  local cell = model.records.cell[msg.id]
  if not model.drafts[msg.id] then return {} end
  if model.phase ~= "live" or sync.busy(model) or not cell or cell.code == nil then
    return { Cmd.notify("Host source unavailable", "error") }
  end
  if Model.dirty(model, msg.id) and not msg.force then
    return { Cmd.notify("Use :MarimoReload! to discard the local cell draft", "error") }
  end
  drafts.reload(model, msg.id)
  if model.sync.state == "blocked" then model.sync.state = "idle" end
  return {}
end

function handlers.invoked_keep(model, msg)
  for id in pairs(model.drafts) do
    if msg.id == "" or msg.id == id then drafts.keep(model, id) end
  end
  return {}
end

function handlers.invoked_open(model)
  return not_granted(model, "notebook.open") or { Cmd.request("notebook.open", Msg.got_reply) }
end

function handlers.invoked_attach(model)
  if model.phase ~= "closed" then return {} end
  model.phase = "connecting"
  return { Cmd.connect() }
end

function handlers.invoked_close(model)
  if Model.unsaved(model) then return { Cmd.notify("Save the notebook with :write before closing the live session") } end
  return { Cmd.detach() }
end

-- Prompts the user responded to ---------------------------------------------

function handlers.answered_input(model, msg)
  return not_granted(model, "input.reply")
    or { Cmd.request("input.reply", Msg.got_reply, { params = { input_id = msg.input }, body = { value = msg.value } }) }
end

function handlers.answered_start_decision(model, msg)
  if msg.generation ~= model.runtime_generation then return {} end
  if not msg.option then
    model.pending_run = nil
    return { Cmd.notify("Runtime not started") }
  end
  model.decisions[msg.decision] = msg.option
  return { start_runtime(model) }
end

---@param model marimo.Model
---@param msg marimo.Msg
---@return marimo.Cmd.Progress?
local function startup_progress(model, msg)
  local kernel = Model.kernel(model)
  local state = kernel and kernel.state or {}
  local run = model.pending_run
  local message
  if model.phase == "live" and (state.status == "starting" or (run and run.started and state.status ~= "ready")) then
    message = state.message ~= "" and state.message or "Starting kernel"
  end
  if message == model.startup_message then return end
  model.startup_message = message
  if message then return Cmd.progress("running", message) end
  if model.phase ~= "live" then return Cmd.progress("cancel", "Notebook disconnected") end
  if state.status == "ready" then return Cmd.progress("success", "Kernel ready") end
  if (msg.type == "got_start_reply" and not msg.result.ok) or (state.status == "ended" and state.outcome.kind == "failed") then
    return Cmd.progress("failed", "Kernel startup failed")
  end
  return Cmd.progress("cancel", "Kernel startup ended")
end

---@param model marimo.Model
---@param msg marimo.Msg
---@return marimo.Cmd[]
function M.update(model, msg)
  local cmds = handlers[msg.type](model, msg)
  local progress = startup_progress(model, msg)
  if progress then table.insert(cmds, 1, progress) end
  return cmds
end

--- The names of the messages `update` handles, for checking against msg.lua.
---@return string[]
function M.handled() return vim.tbl_keys(handlers) end

return M
