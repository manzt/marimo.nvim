# marimo.nvim

A Neovim client for the [marimo host protocol](https://github.com/marimo-team/marimo/blob/main/protocols/host/README.md).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/notebook.gif">
    <source media="(prefers-color-scheme: light)" srcset="assets/notebook-light.gif">
    <img src="assets/notebook-light.gif" width="650" alt="Three notebooks in Rex. Editing a cell on the left streams four rows of output and changes the tide plot. The upper right shows a duplicate definition and the lower right shows type information on hover.">
  </picture>
</p>

## Highlights

- Live editing, execution, and output.
- Inline images with [Kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/).
- Hover, completion, and type diagnostics from notebook-aware language servers.
- Marimo diagnostics for duplicate definitions and dependency cycles.

## Usage

```sh
nvim notebook.py # or notebook.md
```

Run `:MarimoEdit` to attach to the file or start a host if needed. For a Python
or Markdown notebook (`.py`, `.md`, `.markdown`, or `.qmd`), it writes the
buffer first if the file is new or modified. Starting from an unnamed buffer?
Use `:file notebook.py` to give it a name, then run `:MarimoEdit`.

- `:MarimoHelp` lists the keybindings for the current buffer
- `:MarimoOpen` opens the host's web UI in the browser

### Connect to a running host

You can also start other local marimo hosts and [find
notebooks](https://github.com/marimo-team/marimo/blob/main/protocols/host/spec.md#local-discovery)
in Neovim.

```sh
uvx marimo@latest edit --sandbox ./notebooks/
```

Run `:Marimo` and press `e` on a notebook to attach.

<p align="center">
  <img src="assets/notebook-picker.png" width="440" alt="The :Marimo picker shows tides.py running and two other notebooks available in the same project.">
</p>

## Setup

Requires Neovim 0.12+ and marimo 0.26+. With lazy.nvim, add `{ "manzt/marimo.nvim" }`.

Override any of these defaults with `setup`.

```lua
require("marimo").setup({
  host = { cmd = { "uvx", "marimo@latest", "edit", "--sandbox", "--headless" } },
  live_edit = true,     -- send edits as you type
  inline_images = true, -- show PNG output in terminals with Kitty graphics
})
```

Cells use notebook-aware servers enabled with `vim.lsp.enable`, including ty,
ruff, and pyrefly. Run `:lsp restart` from a cell editor to restart its active
clients and resync the open notebooks. From the notebook overview, use
`:lsp restart ty+notebook` or use tab completion to choose a client.
Set `language_servers = false` to disable language servers for cells.
[All options](lua/marimo/config.lua)
