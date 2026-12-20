-- Send local edits to the host, and ask it to save.
--
-- One edit request is in flight at a time. Edits made meanwhile wait and go
-- in the next request. A save follows the edit that precedes it.
--
-- A draft in conflict with the host is not sent, and holds nothing else back:
-- the other cells are sent, saved and run as if it had no draft.

local Cmd = require("marimo.app.cmd")
local Msg = require("marimo.app.msg")
local Model = require("marimo.app.model")
local drafts = require("marimo.app.drafts")

local M = {}

---@param model marimo.Model
---@return boolean
function M.busy(model) return model.sync.state == "sending" or model.sync.saving end

---@param model marimo.Model
---@return marimo.Cmd[]
local function save(model)
  local doc = model.doc
  model.sync.want_save = false
  if not doc or not model.ops["notebook.save"] or doc.etag == doc.saved_etag then return {} end
  model.sync.saving = true
  return { Cmd.request("notebook.save", Msg.got_save_reply, { body = vim.empty_dict(), headers = { ["If-Match"] = doc.etag } }) }
end

M.conflict_notice = "The host changed the same lines of a cell you edited. :MarimoDiff shows your draft, :w! keeps it, :MarimoReload! takes the host's"

--- Send every edited cell. With `persist`, save once the host accepts them.
---@param model marimo.Model
---@param persist boolean
---@return marimo.Cmd[]
function M.flush(model, persist)
  local sync = model.sync
  if model.phase ~= "live" then return { Cmd.notify("Notebook disconnected", "error") } end
  sync.want_save = sync.want_save or persist
  if sync.state == "sending" then return {} end
  drafts.reconcile(model)
  local changes, sent, bases = {}, {}, {}
  for id, draft in pairs(model.drafts) do
    if Model.sendable(model, id) then
      sent[id], bases[id] = draft.text, draft.base.etag
      changes[#changes + 1] = {
        kind = "replace_cell",
        base_etag = draft.base.etag,
        cell = { id = id, code = draft.text, name = draft.base.name, config = draft.base.config },
      }
    end
  end
  if #changes == 0 then
    sync.state = "idle"
    return sync.want_save and save(model) or {}
  end
  if not model.ops["notebook.edit"] then return { Cmd.notify("Host has not granted notebook.edit", "error") } end
  sync.state, sync.sending, sync.again = "sending", sent, false
  local function reply(result) return Msg.got_edit_reply(result, sent, bases) end
  return { Cmd.request("notebook.edit", reply, { body = { changes = changes } }) }
end

--- The stream can advance past a reply before it arrives.
---@param model marimo.Model
---@param doc marimo.protocol.Document
local function update_document(model, doc)
  if not model.doc or doc.version >= model.doc.version then model.doc = doc end
end

---@param model marimo.Model
---@param doc marimo.protocol.Document
function M.accept_document(model, doc)
  update_document(model, doc)
  model.sync.unsaved = model.doc.etag ~= model.doc.saved_etag
end

--- A cell can change or disappear before its document event arrives.
---@param model marimo.Model
---@param doc marimo.protocol.Document
---@param cell marimo.protocol.Cell?
function M.apply_precondition(model, doc, cell)
  update_document(model, doc)
  if not cell then return end
  local current = model.records.cell[cell.id]
  if current and cell.version >= current.version then model.records.cell[cell.id] = cell end
end

--- The host accepted an edit. Its reply carries versions, not source; the
--- source is what was sent.
---@param model marimo.Model
---@param data marimo.protocol.EditResponse
---@param sent table<string, string>
local function accept(model, data, sent)
  for id, version in pairs(data.cells) do
    local cell = model.records.cell[id]
    if version and cell and sent[id] and version.version >= cell.version then
      cell = vim.tbl_extend("force", cell, version, { code = sent[id] })
      model.records.cell[id] = cell
      local draft = model.drafts[id]
      if draft then
        draft.base, draft.conflict = cell, false
      end
    end
  end
  M.accept_document(model, data.document)
end

---@param model marimo.Model
---@param msg marimo.Msg.GotEditReply
---@return marimo.Cmd[]
function M.got_edit_reply(model, msg)
  local sync, result = model.sync, msg.result
  sync.state, sync.sending = "idle", nil
  if result.ok then
    accept(model, result.data, msg.sent)
    drafts.reconcile(model)
    if Model.unsent(model) then
      -- Typing continued while the request was in flight. Send again if a
      -- pause, a save, or a run is waiting; otherwise the next pause will.
      if sync.again or sync.want_save or model.pending_run then return M.flush(model, false) end
      return {}
    end
    return sync.want_save and save(model) or {}
  end
  local problem = result.problem or {}
  if problem.document then
    M.apply_precondition(model, problem.document, problem.cell)
    local _, conflicted = drafts.reconcile(model)
    -- Send again unless that would repeat the refused request, every cell
    -- going out against the version it went out against before. Otherwise
    -- one of them has merged onto the host's new version (now, or when an
    -- event showed that version while the request was on its way), or
    -- stays behind in conflict, or is held while the user types in it.
    local stuck = true
    for id, etag in pairs(msg.bases) do
      if not (Model.sendable(model, id) and model.drafts[id].base.etag == etag) then stuck = false end
    end
    if not stuck then
      local cmds = #conflicted > 0 and { Cmd.notify(M.conflict_notice, "warn") } or {}
      return vim.list_extend(cmds, M.flush(model, false))
    end
  end
  sync.state, sync.want_save, model.pending_run = "blocked", false, nil
  return { Cmd.notify(result.message or "Edit failed", "warn") }
end

---@param model marimo.Model
---@param msg marimo.Msg.GotSaveReply
---@return marimo.Cmd[]
function M.got_save_reply(model, msg)
  local sync, result = model.sync, msg.result
  sync.saving = false
  if not result.ok then return { Cmd.notify(result.message or "Save failed", "warn") } end
  M.accept_document(model, result.data.document)
  return {}
end

return M
