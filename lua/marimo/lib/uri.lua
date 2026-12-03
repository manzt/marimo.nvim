-- Names for the plugin's buffers: `marimo://<host>/<notebook>/...`.

local M = {}

--- Percent-encode a string for use in a URI. Neovim 0.13 names this `vim.uri.encode`
--- and deprecates the older `vim.uri_encode`, which is all 0.12 has.
---@type fun(text: string, rfc?: "rfc2396"|"rfc2732"|"rfc3986"): string
---@diagnostic disable-next-line: deprecated
M.encode = vim.uri and vim.uri.encode or vim.uri_encode

--- The buffer with exactly this name, if there is one.
---@param name string
---@return integer?
function M.buffer(name)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(buf) == name then return buf end
  end
end

return M
