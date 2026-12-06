-- Structural edits from the notebook or minimap. The caller supplies the cells,
-- register, and count while they still describe the key or Ex command.
local Msg = require("marimo.app.msg")
local M = {}

---@type table<string, string[]>
local yanks = {}

-- Vim or another plugin can replace a register between a cell yank and a put.
local function register_cells(register, text)
  local name = register == '"' and vim.fn.getreginfo('"').points_to or register:lower()
  local cells = yanks[name]
  if cells and table.concat(cells, "\n") .. "\n" == text then return cells end
end

local function fresh_id() return "c" .. vim.fn.sha256(vim.fn.tempname() .. tostring(vim.uv.hrtime())):sub(1, 12) end

---@param nb marimo.ui.Notebook
---@param anchor string?
---@param above boolean
---@param count? integer Number of blank cells to insert.
---@param keep_selection? boolean Keep the cursor on the original cell.
---@return string? id The first new cell, once it appears in the notebook.
function M.add(nb, anchor, above, count, keep_selection)
  local cells = {}
  for _ = 1, count or 1 do cells[#cells + 1] = { id = fresh_id(), code = "" } end
  nb:edit_cells(Msg.invoked_insert(anchor or "", above, cells, keep_selection))
  local id = cells[1].id
  if nb.frame and nb.frame.by_id[id] then return id end
end

---@param nb marimo.ui.Notebook
---@param id string?
function M.duplicate(nb, id) nb:edit_cells(Msg.invoked_duplicate_cell(id or "", fresh_id())) end

-- A cell register holds linewise text for other buffers and the original
-- cell boundaries for a later put in any notebook.
local function store_cells(nb, ids, register, deleting)
  if #ids == 0 or register == "_" then return end
  local cells = {}
  for _, id in ipairs(ids) do
    cells[#cells + 1] = table.concat(nb.frame.by_id[id].lines, "\n")
  end
  local text = table.concat(cells, "\n") .. "\n"
  local function write(target)
    local name = target:lower()
    local previous = target ~= name and register_cells(target, vim.fn.getreg(target))
    vim.fn.setreg(target, text, "l")
    yanks[name] = previous and vim.list_extend(vim.list_slice(previous), cells) or cells
  end
  if deleting then
    -- Vim writes a named register first, then rotates the numbered deletes.
    if register ~= '"' then write(register) end
    for i = 9, 2, -1 do
      local to, from = tostring(i), tostring(i - 1)
      vim.fn.setreg(to, vim.fn.getreginfo(from))
      yanks[to] = yanks[from]
    end
    register = "1"
  elseif register == '"' then
    register = "0"
  end
  write(register)
  vim.fn.setreg('"', { points_to = register:lower() })
end

---@param nb marimo.ui.Notebook
---@param ids string[]
---@param register string
function M.yank(nb, ids, register) store_cells(nb, ids, register, false) end

---@param nb marimo.ui.Notebook
---@param ids string[]
---@param register string
function M.delete(nb, ids, register)
  if #ids == 0 then return end
  store_cells(nb, ids, register, true)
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
  local sources = register_cells(register, text) or { (text:gsub("\n$", "")) }
  local cells = {}
  for _ = 1, count do
    for _, code in ipairs(sources) do
      cells[#cells + 1] = { id = fresh_id(), code = code }
    end
  end
  nb:edit_cells(Msg.invoked_insert(anchor or "", above, cells))
end

return M
