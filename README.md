# marimo.nvim

A Neovim client for the [marimo host protocol](https://github.com/marimo-team/marimo/blob/main/protocols/host/README.md).

<p align="center">
  <img src="assets/notebook.gif" width="650" alt="Three notebooks in Rex. Editing a cell on the left streams four rows of output and changes the tide plot. The upper right shows a duplicate definition and the lower right shows type information on hover.">
</p>

## Highlights

- Edit cells as buffers, synced as you type.
- Run cells [reactively](https://docs.marimo.io/guides/reactivity/) with streamed outputs.
- Use [ty](https://docs.astral.sh/ty/), [ruff](https://docs.astral.sh/ruff/), and [pyrefly](https://pyrefly.org/) across cells.
- Catch [multiple definitions](https://docs.marimo.io/guides/understanding_errors/multiple_definitions/) and [cycles](https://docs.marimo.io/guides/understanding_errors/cycles/) as you edit.
- Jump between cells with a [minimap](#jump-between-cells).
- Manage [uv](https://docs.astral.sh/uv/) and [Pixi](https://pixi.sh/) sandbox [packages](#manage-sandbox-packages).
- Attach to [running hosts](#connect-to-a-running-host).

## Installation

Requires Neovim 0.12+ and marimo 0.26+.

To display images inline, use a terminal that supports the [Kitty graphics protocol](https://sw.kovidgoyal.net/kitty/graphics-protocol/).
PNG works directly. For JPEG and WebP, install ImageMagick 7 on the machine
running Neovim and put `magick` on its `PATH`. Animated WebP displays its first
frame. If a cell offers a JPEG and a plain text version, the notebook shows
the text when it can't display the image.

```lua
-- lazy.nvim
{ "manzt/marimo.nvim" }

-- vim.pack
vim.pack.add({ "https://github.com/manzt/marimo.nvim" })
```

## Usage

```sh
nvim notebook.py # or notebook.md
```

Run `:MarimoEdit` to save the notebook and attach, starting a host if needed.

- `:MarimoHelp` lists the commands and keybindings for the current buffer.
- `:MarimoOpen` opens the host's web UI in the browser.
- `:MarimoStart`, `:MarimoRestart`, `:MarimoStop` manage a notebook's runtime.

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

### Jump between cells

`:MarimoMinimap` opens a sidebar with one row per cell. Move through the rows
to jump around the notebook. The graph beside them shows what the current cell
reads from and what depends on it.

<p align="center">
  <img src="assets/notebook-minimap.png" width="650" alt="A cell that assigns height beside the minimap. The minimap lists seven cells and draws height's dependency on amplitude and its use by the plot cell.">
</p>

### Manage sandbox packages

`:MarimoEnv` edits the dependencies of a uv or Pixi notebook sandbox.
Add a requirement, then sync from the panel to watch the host resolve and
install it. Expand a package to browse its dependencies.

<p align="center">
  <img src="assets/notebook-environment.gif" width="440" alt="The environment panel lists marimo and numpy. A polars row is added as a new requirement, the panel reports installing it, and the row then shows polars 2.2.0 with the environment synced.">
</p>

## Configuration

Kernel startup uses Neovim's built-in progress display by default. If you have
[Fidget](https://github.com/j-hui/fidget.nvim) installed, marimo shows progress there automatically.

Add `%{get(b:, 'marimo_kernel_status', '')}` to your statusline to show the kernel status.

Override any of these defaults with `setup`.

```lua
require("marimo").setup({
  host = { cmd = { "uvx", "marimo@latest", "edit", "--sandbox", "--headless" } },
  live_edit = true,     -- send edits as you type
  inline_images = true, -- display images below their cells
})
```

Cells use notebook-aware servers enabled with `vim.lsp.enable`, including ty,
ruff, and pyrefly. Run `:lsp restart` from a cell editor to restart its active
clients and resync the open notebooks. From the notebook overview, use
`:lsp restart ty+notebook` or use tab completion to choose a client.
Set `language_servers = false` to disable language servers for cells.
[All options](lua/marimo/config.lua)
