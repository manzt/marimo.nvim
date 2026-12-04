# marimo.nvim

A client for the [marimo host protocol](https://github.com/marimo-team/marimo/blob/main/protocols/host/README.md).

## Usage

Start a local marimo host for a directory of notebooks.

```sh
uvx marimo@latest edit --sandbox ./notebooks/
```

In Neovim, run `:Marimo` and press `e` on the notebook you want to edit. The
picker finds running hosts on your machine through the protocol’s [local
discovery
records](https://github.com/marimo-team/marimo/blob/main/protocols/host/spec.md#local-discovery).

You can also open a notebook file directly.

```sh
nvim my_notebook.py
```

Run `:MarimoEdit` to attach, which starts a host if needed.

In the notebook, press `i` to edit a cell. `:MarimoHelp` lists the keybindings
for the current buffer. `:MarimoOpen` opens the notebook in the host’s editor.

## Setup

Requires Neovim 0.12+ and marimo 0.26+. With lazy.nvim, add `{ "manzt/marimo.nvim" }`.

Call `setup` only if you want to override a default.

```lua
require("marimo").setup({
  host = { cmd = { "uvx", "marimo@latest", "edit", "--sandbox", "--headless" } },
  live_edit = true,     -- send edits as you type
  inline_images = true, -- show PNG output in terminals with Kitty graphics
})
```

If you enable a notebook-aware Python language server with `vim.lsp.enable`
(for example, ty, ruff, or pyrefly), cells use it automatically. Set
`language_servers = false` in `setup` to turn this off. [All options](lua/marimo/config.lua)
