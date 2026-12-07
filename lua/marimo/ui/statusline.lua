-- Neovim's stock statusline names the buffer with %f. For a notebook or
-- cell that would show the internal marimo:// URI. Use the notebook's name
-- there and keep the rest of the stock format, including its ruler.
local api = vim.api
local M = {}

local stock = api.nvim_get_option_info2("statusline", {}).default --[[@as string]]
local format = stock:gsub("%%f", function()
  return "%{b:marimo_notebook_name}%( %{get(b:, 'marimo_kernel_status', '')}%)"
end, 1)

--- A focused float supplies the global statusline when 'laststatus' is 3.
---@param win integer
function M.show(win)
  local wo = vim.wo[win][0]
  if api.nvim_win_get_config(win).relative ~= "" and vim.o.laststatus ~= 3 then
    wo.statusline = ""
  elseif wo.statusline == "" and vim.go.statusline == stock then
    wo.statusline = format
  end
end

---@param buf integer Notebook or cell buffer.
---@param path string Notebook path from the host catalog.
function M.attach(buf, path)
  vim.b[buf].marimo_notebook_name = vim.fs.basename(path)
  api.nvim_create_autocmd("BufWinEnter", { buffer = buf, callback = function() M.show(0) end })
  api.nvim_create_autocmd("BufWinLeave", { buffer = buf, callback = function()
    local wo = vim.wo[0][0]
    if wo.statusline == format then wo.statusline = "" end
  end })
end

return M
