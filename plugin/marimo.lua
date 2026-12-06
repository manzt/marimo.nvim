if vim.g.loaded_marimo_nvim then return end
vim.g.loaded_marimo_nvim = true

local function command(name, method, desc)
  vim.api.nvim_create_user_command(name, function() require("marimo")[method]() end, { desc = desc })
end

command("Marimo", "pick", "Browse notebooks on running local hosts")
command("MarimoEdit", "edit", "Edit the current notebook file in Neovim, starting a host if needed")
command("MarimoOpen", "open", "Open the current notebook in its host's interface")
