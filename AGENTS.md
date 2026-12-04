# Development

## Notebook architecture

The host owns the notebook and runs its cells. Each attached notebook has its
own Elm-style loop in Neovim.

```text
plugin/                Registers the global Neovim commands
lua/marimo/            Finds hosts, runs each notebook’s loop, and executes effects
  app/                 Defines the model, messages, update, commands, and view
  ui/                  Owns buffers and windows, draws the view, and handles input
  protocol/            Sends host requests and reads the event stream
  lib/notebook_lsp/    Translates cell buffer changes into LSP notebook changes
```

The model holds the host’s last reported notebook state, local cell drafts, and
pending edits and runs. Messages describe what happened. Only the update step
changes the model, and it returns commands describing work for the runtime to
do. The view reads the model and produces a frame for the UI.

For example, pressing the run key in `ui/` sends a message with the selected
cell’s ID. The update step in `app/` decides when the cell is ready to run. The
runtime sends the request through `protocol/`. Streamed output comes back as
another message, and the next frame shows it under the cell.

## Language servers

Reuse the user’s enabled Python language server configurations. A separate
client translates Neovim’s buffer edits into LSP notebook changes for servers
that support notebook sync. Send cells in dependency order when host analysis
is available, so a cell can use a name defined further down the screen.

An open cell buffer supplies its text and version. Other cells get their text
from the model. This lets hover and completion see the current edit while the
server can still diagnose the whole notebook. For servers with an interpreter
setting, use the local kernel’s Python when available.

## Protocol code generation

Generate Lua types and routes from the checked-in OpenAPI document. To refresh
that document from a sibling marimo checkout with its host protocol
dependencies installed, run this from the plugin root. The experimental schema
includes the cell dependency analysis used by the client.

```sh
node ../marimo/packages/host-protocol/scripts/openapi.ts --experimental > protocol/openapi.json
nvim -l scripts/codegen.lua
```

Review the schema and generated changes together. Run `nvim -l tests/run.lua`.

## Modules and documentation

Build a module around one concept. A caller should be able to use it without
learning how it works. Keep helpers local until another concept needs its own
interface.

Write the README as the usage you want someone to try. Keep keybindings in
editor help. Use source comments for details a name or type cannot express,
such as who owns a value or when an event can arrive.

## Commits and pull requests

Use a short imperative title. Add a body when the reader needs to know what
prompted the change or why you chose this approach. Show a before-and-after
example when it explains a change in behavior. A title alone can be enough.
