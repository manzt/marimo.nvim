# marimo.nvim

A Neovim client for the [marimo host protocol](https://github.com/marimo-team/marimo/blob/main/protocols/host/README.md): find, edit, and run the notebooks a marimo host is serving.

Requires Neovim 0.12 or newer and marimo 0.26 or newer. `:MarimoEdit` starts hosts with [uv](https://docs.astral.sh/uv/) unless you change `host.cmd`.

## Install

```lua
-- lazy.nvim
{ "manzt/marimo.nvim" }
```

## Use

| Command | Action |
| --- | --- |
| `:Marimo` | A menu of every notebook on the running hosts, those with a kernel first: Enter shows a notebook's details, `e` edits, `s` starts a kernel, `X` stops one, `R` restarts, `<C-f>` narrows to one host (and `X` on that line stops the host), `?` lists the keys |
| `:MarimoEdit` | Attach to the current notebook file, starting a host if none serves it |
| `:MarimoOpen` | Show the notebook in the host's own interface |

A cell that is waiting for a kernel says so on its top edge. For the rest, add the notebook's status to your statusline, as you would fugitive's: `%{v:lua.require'marimo'.statusline()}` gives `[marimo ● ready]`, and nothing in a buffer that is not a notebook. `vim.b.marimo_status` is the same without the brackets.

What marimo finds wrong with the notebook as a notebook, a name two cells define or cells that depend on each other, shows as diagnostics from `marimo`, in the cell and on the notebook, so `]d`, `[d` and `<C-w>d` work on them.

Cells get the Python language servers you have enabled with `vim.lsp.enable`, where the server takes notebooks (ty, ruff and pyrefly do): hover, completion, go to definition and diagnostics work in a cell, and a name is known wherever in the notebook it is defined. Each runs as a second client, `ty+notebook`. While the notebook has a kernel running on this machine, ty and pyrefly read packages from the kernel's Python.

In the notebook overview, `j`/`k` select a cell, `<CR>` edits it, `<C-CR>` runs it, and `:w` saves. `o`/`O` add a cell, `dd` deletes, `yy` yanks, `p`/`P` paste, `[e`/`]e` move, and `u` undoes. `V` selects the whole cell. Use `j` or `k` to extend the selection, then `y` to yank or `d` to delete. For example, `V2jy` yanks three cells. Inside a cell you are in an ordinary buffer, and `<Esc>` in Normal mode returns to the notebook. `:MarimoHelp` lists the rest.

## Configure

Notebook and cell mappings are buffer-local. You can override or remove them in a `FileType` autocmd or an `after/ftplugin` file. Use `marimo-notebook` for the overview. Cell editors use `python` and have buffer names beginning with `marimo://`.

`setup` is optional. These are the defaults:

```lua
require("marimo").setup({
  host = {
    -- Starts a host for a notebook file. The file is appended.
    cmd = { "uvx", "marimo@latest", "edit", "--sandbox", "--headless" },
  },
  live_edit = true, -- false: send edits only on write or run
  inline_images = true, -- draw PNG output; needs a terminal with Kitty graphics
  -- language_servers: what is particular to each Python language server, by its config's name.
  --   false gives cells to none. A server not named is used as it is. The defaults know ty and pyrefly.
  --   language_servers = { name = {
  --     python = function(python) return settings end, -- how it is told the kernel's Python
  --     fileless = true,                               -- give it the notebook's marimo:// name, not its file
  --   } }
})
```

## Design

Elm-style, one loop per attached notebook: `update(model, msg)` returns commands, `view(model)` returns a frame, and `ui/` patches Neovim to match it.

- `app/` is pure. `update` never calls `vim.api` or `vim.uv`, and a test checks that.
- `ui/` and `effects.lua` never write the model; they send messages back.
- Lua only: the plugin runs no Python of its own.
- Protocol types are generated from marimo's OpenAPI document (`nvim -l scripts/codegen.lua`).
- Only what the host sends is rendered. What it can't send is tracked in #7.

Work left is in the [issues](https://github.com/manzt/marimo.nvim/issues).
