-- While a notebook is attached, its source file is read-only in this Neovim.
--
-- The host owns the file then, and writes it when asked to save. Only normal
-- file buffers in this Neovim instance take part in the lock.

local api = vim.api

local M = {}

local holders = {} ---@type table<string, integer> How many notebooks hold each path.
local held = {} ---@type table<integer, { path: string, modifiable: boolean, readonly: boolean }>

--- The real path of a normal file buffer.
---@param buf integer
---@return string?
function M.path(buf)
  if vim.bo[buf].buftype ~= "" then return end
  local name = api.nvim_buf_get_name(buf)
  if name ~= "" then return vim.uv.fs_realpath(name) or vim.fs.normalize(name) end
end

---@param file string
---@return string
local function resolve(file) return vim.uv.fs_realpath(file) or vim.fs.normalize(file) end

local function restore(buf)
  local old = held[buf]
  if not old then return end
  held[buf] = nil
  vim.bo[buf].modifiable, vim.bo[buf].readonly = old.modifiable, old.readonly
end

local function apply(buf)
  local path = M.path(buf)
  if held[buf] and held[buf].path ~= path then restore(buf) end
  if not path or not holders[path] then return end
  if not held[buf] then
    held[buf] = { path = path, modifiable = vim.bo[buf].modifiable, readonly = vim.bo[buf].readonly }
  end
  vim.bo[buf].modifiable, vim.bo[buf].readonly = false, true
end

local group = api.nvim_create_augroup("marimo-source-lock", { clear = true })
api.nvim_create_autocmd({ "BufEnter", "BufReadPost", "BufFilePost" }, {
  group = group,
  callback = function(event) apply(event.buf) end,
})
api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(event) held[event.buf] = nil end })

--- Whether writing to this file would bypass a notebook that holds it.
---@param file string
---@return boolean
function M.held(file) return holders[resolve(file)] ~= nil end

-- Stop `:write!`, and writes from other buffers, from replacing the file. A
-- Lua error here would be reported and the write would go ahead; only an
-- uncaught Vim exception aborts it. A copy written elsewhere is allowed.
api.nvim_create_autocmd("BufWritePre", {
  group = group,
  command = [[if v:lua.require'marimo.ui.source_lock'.held(expand('<afile>:p'))]]
    .. [[ | throw 'marimo: save this file from its notebook' | endif]],
})

--- Whether a loaded buffer has unwritten changes to this file.
---@param file string?
---@return boolean
function M.unsaved(file)
  if not file then return false end
  local path = resolve(file)
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and M.path(buf) == path then return true end
  end
  return false
end

--- Lock a file. Returns the function that releases it.
---@param file string?
---@return fun() release
function M.hold(file)
  if not file then return function() end end
  local path = resolve(file)
  holders[path] = (holders[path] or 0) + 1
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) then apply(buf) end
  end
  local released = false
  return function()
    if released then return end
    released = true
    holders[path] = holders[path] - 1
    if holders[path] > 0 then return end
    holders[path] = nil
    for buf, old in pairs(held) do
      if old.path == path then
        restore(buf)
        if api.nvim_buf_is_loaded(buf) and not vim.bo[buf].modified then
          -- Pick up what the host saved before direct editing resumes.
          local autoread = vim.bo[buf].autoread
          vim.bo[buf].autoread = true
          pcall(vim.cmd.checktime, { args = { tostring(buf) }, mods = { silent = true } })
          vim.bo[buf].autoread = autoread
        end
      end
    end
  end
end

return M
