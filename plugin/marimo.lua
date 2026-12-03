if vim.g.loaded_marimo_nvim then return end
vim.g.loaded_marimo_nvim = true

local function command(name, method, desc)
  vim.api.nvim_create_user_command(name, function() require("marimo")[method]() end, { desc = desc })
end

command("Marimo", "pick", "Pick a notebook from running marimo hosts")
command("MarimoEdit", "edit", "Attach to the current notebook file, starting a host if needed")
command("MarimoOpen", "open", "Show the current notebook in the host's own interface")
