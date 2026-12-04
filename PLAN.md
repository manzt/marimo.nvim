# Design

A ground-up Lua implementation. The previous plugin is at the `legacy`
bookmark (`eb2647c9`) as a behavioural reference; only the three modules
listed under [What carries over](#what-carries-over) came across.

## Decisions

| Decision | Choice |
| --- | --- |
| Starting point | Blank tree and new architecture |
| Architecture | Elm-style: model, messages, commands, view |
| Language | Lua only. The plugin ships and runs no Python |
| Neovim | 0.12 or newer; tested on 0.12.7 and on nightly |
| Protocol types | Generated in this repo from marimo's OpenAPI document |
| Transport | `vim.uv` TCP with hand-written HTTP/1.1 and SSE parsers |
| Rendering | Only what the host protocol delivers. No external renderers; anything that cannot be shown is recorded as a protocol gap |
| Cell editing | One buffer per cell in a floating editor, as today |
| Host launch | A configurable command; discovery still reads marimo's `hosts-v1` records |

## The loop

One loop instance runs per attached notebook.

```
keypress / host event / HTTP reply
        │  Msg
        ▼
   update(model, msg) ──► list of Cmd ──► effects run them, results come back as Msg
        │
        └─► view(model, env) ──► Frame ──► ui/ patches Neovim to match
```

- **Model.** One plain table per notebook: host records, draft text per cell,
  sync state. Only `update` writes to it, in place.
- **Msg.** A fact about the outside world, in the past tense, built through a
  typed constructor in `app/msg.lua`. Its first word says who caused it:
  `received_` and `lost_` for the host, `got_` for a reply to a request,
  `invoked_` for a command the user ran, and so on. A message never says what
  to do about it.
- **update and Cmd.** `update` changes the model and returns commands. It
  never calls `vim.api` or `vim.uv`; a test enforces that. A command with an
  answer carries the constructor of the message to send back.
- **view and Frame.** `view` derives buffer lines, cell spans, signs, output
  rows and the modified flag. `ui/` diffs each Frame against the previous one.
- **Retained results.** When a cell runs again the host removes its previous
  execution and output before publishing the new one. The model keeps each
  cell's last completed result apart from the host's records, as marimo's own
  frontend does, so the old output stays on screen until the new run shows
  something.

There are no subscriptions. The plan had them for the event stream and for
timers, but both turned out to be the model sending messages to itself. The
stream is now one `connect` command that owns its cursor and retries, and the
edit debounce lives in the cell editor, which reports `paused_editing`.

### Rules

- `ui/` and `effects.lua` never write the model. They receive a Frame or a
  command and send back messages.
- Cursor, selection, the open editor, folds and undo stay in Neovim. A handler
  reads them when the event fires and puts the value in the message.
- Dispatch is synchronous and non-reentrant. Rendering is coalesced and
  deferred, because `on_lines` runs under textlock.
- Cell buffers are written back from their drafts right after every message
  that did not come from `on_lines`, so a keystroke never reports text that
  lacks a change the host just made.
- One exception to purity: `:w` must finish before it returns, so its handler
  dispatches and then waits until the host has answered.

## Other clients

A browser or an agent can change the notebook while it is attached.

- **Edits go out at each pause, in Insert mode too.** Every edit the host
  accepts gives the cell a new version, so another client's edit based on
  older text is refused by the host instead of colliding here.
- **Changes come in at once, except to the cell being typed in.** That cell
  catches up when the user leaves Insert mode, runs, or saves.
- **A conflict is per cell.** A draft that changed the same lines as the host
  is not sent; the other cells are sent, saved and run as usual. `:w` reports
  the cell it left out. `:w!` keeps the draft, `:MarimoReload!` takes the
  host's, and `:MarimoDiff` shows the difference.
- **A cell another client changed is marked** on its top edge and on the left
  edge of its new lines, until the user has been on the cell and left it. The
  loop knows its own changes by the request key the host puts on each event.

## Layout

```
plugin/marimo.lua        user commands; loads nothing until used
lua/marimo/
  init.lua               setup() and the public API
  config.lua             defaults and validation
  runtime.lua            the loop
  launch.lua             find a host, else start one, wait for its record, attach
  discovery.lua          read and verify hosts-v1 records; list notebooks
  effects.lua            command interpreters, including the event stream

  app/                   pure
    model.lua  msg.lua  cmd.lua
    update.lua           one handler per message
    remote.lua           host events → mirror of host records
    drafts.lua           local edits, three-way merge, conflicts
    sync.lua             when to send edits and saves; acks and rejections
    freshness.lua        which results are current or outdated
    view.lua

  protocol/
    types.lua  routes.lua    generated
    client.lua               request() and stream() over vim.uv, with the byte parsers

  ui/                    Frame → Neovim
    notebook.lua  editor.lua  keymaps.lua  images.lua  source_lock.lua

  lib/                   pure helpers
    text.lua  markdown.lua  html.lua  media.lua
scripts/codegen.lua      nvim -l scripts/codegen.lua
protocol/openapi.json    vendored from marimo 53502d58e, the experimental contract
tests/                   nvim -l tests/run.lua
```

The notebook picker is a window of the plugin's own (`ui/picker.lua`), not `vim.ui.select`, laid out the way mason.nvim lays out its packages, which the user chose over several trees of hosts and projects. The window has one size, a share of the editor's, whatever it shows; a window sized to its content jumped each time a row opened. Under a centered title are two flat lists, each under a heading with a count: "Running", every notebook with a kernel on any host, and "Available", the rest, the latest changed first. A notebook is in one list or the other, never both. Every line sits on one grid: headings at one column, a notebook's marker one step in, and a second column that starts at the same place for every row, reckoned from all the notebooks so that a filter moves nothing. In that column is the notebook's host, named by the directory it serves, with its port only when two hosts serve one directory. A notebook in a project with no directory (marimo's "Open notebooks") carries its host's name like the others.

Hosts have no rows. `<C-f>` narrows both lists to one host, chosen with `vim.ui.select` from every host there is, and a line above the lists says so, as mason's language filter does. Without a filter the line is still there and names the key. That line is the one row a host has: `X` on it stops the host, after a question that gives its name, port and pid. `<Esc>` clears the filter, and closes the menu when there is none. Enter never leaves the menu: on a notebook it shows what is known about it in place, as mason does for a package, with the name bold and below it the file, the kernel, the host, when it changed, and the keys that act on it. One notebook is open at a time. `e` edits the notebook. `s` starts a kernel. A capital loses a kernel and asks first, with the question under the row and a `y` to go on: `X` stops a kernel and `R` restarts one. `?` puts a help page in place of the lists, built as mason's table is: what a key does and then the key, then the markers. The user asked for no prose there. `/` is Vim's own search. A notebook keeps the cursor when it moves from one list to the other.

The menu is live while it is open (`discovery.watch`). Each host's catalog stream stays open, so a kernel that starts, a notebook that is made and a runtime that ends show as the host says them, with no polling. The directory of host records is watched, so a host that starts shows too. A stream that closes is how a host that died without removing its record is noticed: the records are read again, and a host that is still there is tried again with a wait that doubles. A question under a row stays through these redraws. `r` reads the records again and reopens any stream that is waiting to. Closing the menu closes every stream. `launch.lua` still reads a snapshot once, since it only needs to find one notebook.

## Configuration

```lua
require("marimo").setup({
  host = {
    cmd = { "uvx", "marimo@latest", "edit", "--sandbox", "--headless" }, -- file appended, or function(file) -> string[]
    startup_timeout_ms = 180000,
  },
  live_edit = true,
  inline_images = true,
})
```

`marimo edit` publishes its host record whenever it serves in edit mode, so the
launch command only has to start a host. The plugin matches the new host to the
file by path, not by process id.

## Rendering

| Media | Shown as |
| --- | --- |
| `text/plain`, console text, errors | Text |
| `image/png`, including figures from `plt.show()` | Inline, cropped to the rows on screen, with the Kitty graphics protocol |
| `text/html`, `text/markdown` | Generic HTML-to-text projection in Lua (pending, see open questions) |
| marimo custom elements, Vega-Lite, everything else | A labelled placeholder; `:MarimoOpen` shows it in the host interface |

The notebook says what it is doing in two places. A cell that was asked to run while there is no kernel carries a label on its top edge and the queued sign, from the moment the kernel is asked for until the run is with the host; the view reads `model.pending_run` for this. The notebook's status as a whole is `frame.status`: its connection until it is live, then its kernel (no kernel, starting, ready, running N cells, stopping, failed). It is put in `b:marimo_status` on the notebook's buffer and on each cell's, and `require("marimo").statusline()` wraps it for a statusline, as fugitive does; the plugin takes no screen line of its own for it. While a kernel starts, both show the host's own note in place of "starting" when it sends one (`RuntimeStarting.message`, which marimo fills with "Preparing the environment" and then "Starting the kernel").

### Protocol gaps this exposes

1. A media item carries one representation, with no plain-text or PNG fallback
   a client can request.
2. Table data exists only inside frontend element attributes.
3. Widgets have no current-value record and no operation to set a value.
4. Vega-Lite arrives as a spec with no raster.

## What carries over

| Old file | What carries over | New home |
| --- | --- | --- |
| `lua/marimo/text.lua` | Diff, patch, three-way merge, cursor translation | `lib/text.lua` |
| `lua/marimo/results.lua` | Freshness rules | `app/freshness.lua` |
| `lua/marimo/markdown.lua` | Treesitter highlighting and the word wrapper | `lib/markdown.lua` |

`tests/notebook.lua` and the old README are the list of behaviours to
reproduce. `python/output_text.py` is the reference for which HTML tags the
projection handles.

## Status

| Phase | Work | State |
| --- | --- | --- |
| 1 | Codegen, client, discovery | Done |
| 2 | Event reducer and freshness | Done |
| 3 | Runtime, Frame renderer, picker | Done |
| 4 | Drafts, sync, save, conflicts, add/move/delete | Done |
| 5 | Run, run stale, run all, status signs, interrupt, input reply | Done; cancelling one run is not |
| 6 | `:MarimoEdit`, launch config, source lock, decisions | Done |
| 7 | HTML projection, markdown, inline PNG | Done |
| 8 | Language server over cells in dependency order | Not started |

Verified by 54 tests (`nvim -l tests/run.lua`), which include driving the
notebook and cell editor with keys; a clean lua-language-server check; and
headless runs against a host from a marimo dev checkout covering attach,
edit, merge, conflict, run, save, restructure, launch and detach.

### Known gaps

- Images: one per cell, PNG only, and no test can check the pixels.
- Restarting or stopping the runtime, and cancelling one run.
- The decision prompt and `:MarimoInput` have unit coverage only.
- The default launch command has not been run against a released marimo.

## Phase 0 findings

- **Transport works.** A `vim.uv` client of about 130 lines decoded chunked
  event streams and `Content-Length` replies from a host started from a marimo
  dev checkout, then started a runtime and followed a run to its outputs.
- **Unknown events arrive.** The host sent `analysis` and `marimo` events that
  are not in the stable OpenAPI document. The reducer ignores unknown kinds.
- **Tagged unions type-check.** lua-language-server 3.19.2 narrows on
  `msg.type == "x"` and rejects unknown tags. It does not flag a malformed
  table literal, hence constructors only.
- **The draft echo loop is safe.** `on_lines` fires synchronously inside
  `nvim_buf_set_lines`, so a flag separates the renderer's writes from user
  edits. Writing another buffer from `on_lines` fails with `E565`.
- **Remote edits enter undo history.** Mid-insert, one `u` reverts the user's
  typing and the remote change together, and so does a remote change written
  right after Insert mode ends. Remote edits to a cell are therefore held
  while its editor is in Insert mode, and each is written as an undo step of
  its own. A later `u` still reverts the other client's change.
- **`virt_lines_overflow = "wrap"` wraps mid-word** and ignores `linebreak`. It
  suits console output; markdown keeps its word wrapper.
- **A Lua-closure `foldexpr` keeps closed folds** across text changes and a
  forced recompute. It replaces re-creating manual folds.

## Language server

Two features, built on one piece of data. The data and marimo's own diagnostics are built; notebook sync is not.

### The data: marimo's analysis

The host's `analysis` stream kind gives, for one revision of the document, each cell's `defs`, `refs`, `parents` (its direct dependencies) and `diagnostics`. It is the one feature of marimo's experimental contract, which is the stable contract with features added, so the bindings are generated from the experimental spec (`openapi.ts --experimental`): five schemas more, three unions wider, no path changed. The model keeps the latest analysis whole (`model.analysis`), and the notebook's stream asks for the kind.

### Our own diagnostics

marimo's diagnostics (a name defined twice, a cycle) go to `vim.diagnostic` under a `marimo` source, on the cells and on the notebook view. No language server is involved.

The view places each finding in its cell's source (`CellView.diagnostics`): the host's range, which counts UTF-16 units in the text it analysed, becomes a row and a byte column kept inside the text that is here, and a finding with no range sits at the cell's start. A finding names the other cells it involves, and those go into its message, one to a line, each called by its place in the notebook ("cell 2: Defines x"). The host writes cell ids into what it says of those cells ("Depends on vblA through p"); a word there that is a cell's id is replaced. `ui/diagnostics.lua` sets them on a cell's buffer as they are and on the notebook's buffer moved down to the cell's source, and only when they changed.

Where this falls short:

- On the notebook, a finding on a cell's first line has its sign hidden by the cell's own status sign, which takes the one sign column.
- An id that is also an ordinary word would be replaced where it is not meant.
- A finding sits where the host saw it until the host has analysed again. A line typed above a flagged one leaves the mark a line too high for about two thirds of a second (662 ms measured against marimo 0.26.0; the plugin sends the edit at once, so the time is the host's). Carrying a position through the difference between the text analysed and the text here would fix it, and the pending document needs the same, so it is left for that step.
- The stream asks for the `analysis` kind by name, and a host refuses a kind it does not know. Every release that speaks this protocol knows it (0.26.0, 0.26.1), so nothing falls back to a stream without it.
- Not tried against a host: a cell deleted or moved while it is flagged, and a finding that is not an error.

### Not planned yet: a fix for a name defined twice

A code action that makes the name local to the cell (`x` to `_x`). Put off until the user's servers work in cells. What is known:

- The graph cannot say which cell should keep the name: a reader has every definer as a parent, and `refs` is by name. So the action belongs to the cell the cursor is in, and its title says what the readers will then get.
- The host gives one range and no name, so renaming every use in the cell needs either scope rules of our own or more from marimo. A language server's rename is wrong for this: it sees the name as shared and renames the readers.
- Neovim's code-action key asks only language-server clients, so the plugin would need a small server of its own on cell buffers.
- What to ask of marimo: that a diagnostic carry its fixes as data, `fixes: [{ title, edits: [{ cell_id, range, new_text }] }]`, good for the `document_etag` the analysis names. The host builds the finding from the name and then keeps only the sentence, and it marks one place, the first binding. A name alone, or every place the name is, would still leave us its rules: `import numpy` becomes `import numpy as _numpy`, and `_x` may be taken. An operation that renames on the host was set aside: the change would come back as another client's, outside undo and against any draft.

### Notebook sync for the user's servers

Cells can use a name above the cell that defines it, so a server that reads cells in display order reports false errors. LSP's notebook model takes a list of cell documents and servers analyse them in the order the client sends, so the plugin sends them in dependency order, a topological sort of `parents`.

Neovim has no notebook sync. It knows the method names, does not advertise the capability, and sends `textDocument/didOpen` for each attached buffer. It also does not attach the user's servers to cells, since `vim.lsp.enable` skips a buffer with a `buftype`. So the plugin starts the clients itself, through a layer that sits on the connection.

That layer is generic: it knows nothing of marimo, ty or ruff (`lib/notebook_lsp.lua`).

- For each enabled config for the cells' filetype (`vim.lsp.get_configs`), it starts a second client under its own name, with the user's `cmd`, `settings` and `capabilities`, and with `cmd` wrapped. An already running client cannot be wrapped, and `vim.lsp.start` would reuse it and send cells as ordinary files.
- It adds the notebook capability to `initialize` and reads `notebookDocumentSync` from the answer. A server that does not offer it, or whose selector does not match the notebook, is given no cells: nothing is better than false errors. ty 1.0.0 and ruff 0.17.6 both offer it, for any notebook whose cells are Python.
- It turns `textDocument/didOpen`, `didChange` and `didClose` for a cell's URI into `notebookDocument` messages, and keeps the notebook's version.
- It is given the whole notebook as data, `{ uri, type, cells = { { uri, language, text } }, settled }`, cells in the order the server should read them, and sends the difference from what the server holds. Which order that is belongs to the caller; dependency order is marimo's, and another kind of notebook would send display order.

The app derives that value from the model, as it derives a Frame: text from drafts where there are any and from the host's cells otherwise, order from the analysis.

### A pending document

The server's notebook may be ahead of the host. Text goes to the server as it is typed; the order follows when the host has accepted the text and analysed it. The document is `settled` when no draft is unsent and the analysis is of the document's current etag, and pending otherwise.

While it is pending the order may be wrong for the text, so a name just used can be reported as undefined for a moment. Diagnostics are shown as they come all the same, and nothing is held back: the user asked that it feel snappy, and a held answer is a slow one. When a notebook settles with a new order the layer asks Neovim to pull again (`workspace/diagnostic/refresh`), since a reorder changes no buffer and Neovim pulls only for a buffer that changed. That pull is what takes the false error away.

It does not always settle: with live edit off a draft waits for a save or a run, a draft in conflict is not sent, a cycle has no order, and a host without `parents` gives none. Display order is the fallback.

### Not solved

- Cell-private `_` names are local to a cell in marimo and shared in a notebook server, which misses errors marimo would raise.
- The host does not say which Python the kernel uses, so a sandboxed notebook's imports do not resolve.
- Only open cells have buffers, and Neovim pulls only for buffers, so only open cells get a server's diagnostics. A result that names a cell with no buffer (definition, rename) needs that cell's buffer made from the model on demand.
- A server that pushes diagnostics names cells Neovim has no buffer for, and Neovim adds a buffer for any name it is sent. The layer has to keep those back.
- Reordering an open notebook (`notebookDocument/didChange` with a change of structure) is untested with any server. Closing and opening the notebook again is the fallback.

### Order of work

1. The spec, the types, and `analysis` in the model. Done.
2. marimo's diagnostics. Done.
3. The layer, against a server made up in the test process, then ty and ruff.
4. Reordering, and the pending document.
5. Cells with no buffer: results that name them, and their diagnostics on the notebook view.

## Open questions

1. What "register" means for host launch. The plan assumes it is the host
   publishing its discovery record.
2. Whether generic HTML-to-text projection in Lua is acceptable, with marimo's
   custom elements left as gaps.
