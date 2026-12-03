-- Keep local cell drafts in step with the host's cells.

local text = require("marimo.lib.text")

local M = {}

--- Start a draft for a cell, or return the one it has.
---@param model marimo.Model
---@param id string
---@return marimo.Draft?
function M.ensure(model, id)
  local cell = model.records.cell[id]
  if not model.drafts[id] and cell and cell.code then
    model.drafts[id] = { base = cell, text = cell.code, conflict = false, orphan = false }
  end
  return model.drafts[id]
end

--- Fold the host's current cells into every draft.
---
--- A draft with no local change follows the host. A draft that changed other
--- lines than the host did is merged. A draft that changed the same lines is
--- left alone and marked as a conflict.
---
--- The draft being typed in is not given new text: written into a buffer in
--- Insert mode, the host's change would share an undo step with the typing.
--- It catches up when the user leaves Insert mode, or on `release`.
---@param model marimo.Model
---@param release? boolean Fold the host's changes into the cell being typed in too.
---@return string[] orphaned Cells the host deleted while they had local edits.
---@return string[] conflicted Cells whose draft has just come into conflict.
function M.reconcile(model, release)
  local orphaned, conflicted = {}, {}
  local order = model.doc and model.doc.order or {}
  for id, draft in pairs(model.drafts) do
    local cell = model.records.cell[id]
    if not cell or cell.code == nil then
      local dirty = draft.text ~= draft.base.code
      draft.conflict = dirty
      if dirty and not draft.orphan and not vim.tbl_contains(order, id) then
        draft.orphan = true
        orphaned[#orphaned + 1] = id
      end
    elseif cell.version >= draft.base.version then
      draft.orphan = false
      if draft.text == cell.code then
        draft.base, draft.conflict = cell, false
      elseif cell.etag ~= draft.base.etag then
        if model.sync.sending and model.sync.sending[id] == cell.code then
          -- The host is echoing the edit in flight: local text is already newer.
          draft.base, draft.conflict = cell, false
        elseif release or model.typing ~= id then
          local merged = draft.text == draft.base.code and cell.code or text.merge(draft.base.code, draft.text, cell.code)
          if merged == nil and not draft.conflict then conflicted[#conflicted + 1] = id end
          draft.conflict = merged == nil
          if merged then
            draft.text, draft.base = merged, cell
          end
        end
      else
        -- Based on what the host has: a cell that was removed and has come
        -- back as it was leaves nothing to settle.
        draft.conflict = false
      end
    end
  end
  return orphaned, conflicted
end

--- Settle a conflict in the draft's favour: treat the host's cell as read, so
--- the draft is sent as a change to it.
---@param model marimo.Model
---@param id string
function M.keep(model, id)
  local draft, cell = model.drafts[id], model.records.cell[id]
  if draft and draft.conflict and cell and cell.code then
    draft.base, draft.conflict = cell, false
  end
end

--- Throw away a draft's local edits.
---@param model marimo.Model
---@param id string
function M.reload(model, id)
  local draft, cell = model.drafts[id], model.records.cell[id]
  if draft and cell and cell.code then
    draft.text, draft.base, draft.conflict, draft.orphan = cell.code, cell, false, false
  end
end

return M
