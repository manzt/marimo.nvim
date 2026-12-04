-- Structural edits from the notebook overview. The caller supplies the cells,
-- register, and count while they still describe the key or Ex command.
local Msg = require("marimo.app.msg")
local M = {}

---@type table<string, { text: string, cells: string[] }>
local yanks = {}

local function register_name(register)
  if register == '"' then return vim.fn.getreginfo('"').points_to or "0" end
  return register:lower()
end

local function fresh_id() return "c" .. vim.fn.sha256(vim.fn.tempname() .. tostring(vim.uv.hrtime())):sub(1, 12) end

---@param nb marimo.ui.Notebook
---@param anchor string?
---@param above boolean
---@return string? id The new cell, once it appears in the notebook.
function M.add(nb, anchor, above)
  local id = fresh_id()
  nb:edit_cells(Msg.invoked_insert(anchor or "", above, { { id = id, code = "" } }))
  if nb.frame and nb.frame.by_id[id] then return id end
end

---@param nb marimo.ui.Notebook
---@param id string?
function M.duplicate(nb, id) nb:edit_cells(Msg.invoked_duplicate_cell(id or "", fresh_id())) end

--- Keep cell divisions alongside the text last written to a Vim register.
---@param nb marimo.ui.Notebook
---@param ids string[]
---@param register string
function M.yank(nb, ids, register)
  if #ids == 0 then return end
  local cells = {}
  for _, id in ipairs(ids) do
    cells[#cells + 1] = table.concat(nb.frame.by_id[id].lines, "\n")
  end
  local text = table.concat(cells, "\n") .. "\n"
  vim.fn.setreg(register, text, "l")
  local name = register_name(register)
  local stored, previous = vim.fn.getreg(register), yanks[name]
  -- An uppercase register appends. Keep earlier boundaries if its text still matches.
  if previous and register:match("^[A-Z]$") and stored == previous.text .. text then
    cells = vim.list_extend(previous.cells, cells)
    text = stored
  end
  yanks[name] = stored == text and { text = text, cells = cells } or nil
end

---@param nb marimo.ui.Notebook
---@param ids string[]
---@param register string
function M.delete(nb, ids, register)
  if #ids == 0 then return end
  M.yank(nb, ids, register)
  nb:edit_cells(Msg.invoked_delete_cells(ids))
end

---@param nb marimo.ui.Notebook
---@param anchor string?
---@param above boolean
---@param register string
---@param count integer
function M.put(nb, anchor, above, register, count)
  local text = vim.fn.getreg(register)
  if text == "" then return end
  local yanked = yanks[register_name(register)]
  local sources = yanked and yanked.text == text and yanked.cells or { (text:gsub("\n$", "")) }
  local cells = {}
  for _ = 1, count do
    for _, code in ipairs(sources) do
      cells[#cells + 1] = { id = fresh_id(), code = code }
    end
  end
  nb:edit_cells(Msg.invoked_insert(anchor or "", above, cells))
end

return M
