-- Names for the plugin's buffers: `marimo://<host>/<notebook>/...`.

local M = {}

--- Percent-encode a string for use in a URI. Neovim 0.13 names this `vim.uri.encode`
--- and deprecates the older `vim.uri_encode`, which is all 0.12 has.
---@type fun(text: string, rfc?: "rfc2396"|"rfc2732"|"rfc3986"): string
---@diagnostic disable-next-line: deprecated
M.encode = vim.uri and vim.uri.encode or vim.uri_encode

---@type fun(text: string): string
---@diagnostic disable-next-line: deprecated
M.decode = vim.uri and vim.uri.decode or vim.uri_decode

---@type fun(path: string): string
---@diagnostic disable-next-line: deprecated
M.from_fname = vim.uri and vim.uri.from_fname or vim.uri_from_fname

--- The name a notebook's buffers start with.
---@param host string The host's key.
---@param id string The notebook's id.
---@return string
function M.notebook(host, id) return ("marimo://%s/%s"):format(M.encode(host), M.encode(id)) end

--- The name of a cell's buffer, which is also the cell's URI to a language server.
---@param notebook string What `M.notebook` gave.
---@param id string The cell's id.
---@return string
function M.cell(notebook, id) return ("%s/cell/%s.py"):format(notebook, M.encode(id)) end

--- The cell a name is for, if it is the name of one of this notebook's cells.
---@param notebook string What `M.notebook` gave.
---@param name string A buffer's name, or a URI a language server gave.
---@return string? id
function M.cell_id(notebook, name)
  local head = notebook .. "/cell/"
  if name:sub(1, #head) ~= head or name:sub(-3) ~= ".py" then return nil end
  return M.decode(name:sub(#head + 1, -4))
end

--- The buffer with exactly this name, if there is one.
---@param name string
---@return integer?
function M.buffer(name)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf) == name then return buf end
  end
end

return M
