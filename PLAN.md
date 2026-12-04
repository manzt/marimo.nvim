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
    diagnostics.lua      marimo's findings and the language servers', through vim.diagnostic
    lsp.lua              keeps the notebook open on the user's language servers
    jumps.lua            where a jump out of a cell goes, and the way back
    popup.lua            a hover or diagnostic popup opened from a short cell

  lib/                   helpers that know nothing of marimo
    text.lua  markdown.lua  html.lua  media.lua  uri.lua
    notebook_lsp/        LSP's notebook model for Neovim's client
      wire.lua             pure: what to say to a server
      init.lua             the servers, and the proxy on each connection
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

Two features, built on one piece of data: marimo's own diagnostics, and the user's language servers in cells.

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

Built, then written again once it worked. The first version grew by one fix per defect found in use; the second keeps what was learned and has one way of doing each thing.

Cells can use a name above the cell that defines it, so a server that reads cells in display order reports false errors. LSP's notebook model takes a list of cell documents and servers analyse them in the order the client sends, so the plugin sends them in dependency order.

Neovim has no notebook sync. It sends `textDocument/didOpen` for each attached buffer, and `vim.lsp.enable` skips a buffer with a `buftype`, so the user's servers never see a cell. The plugin starts clients itself, through a layer on the connection.

**The layer** (`lib/notebook_lsp/`) knows nothing of marimo or of any server. It is given a notebook as data, `{ uri, type, cells = { { uri, language, text } } }`, cells in reading order, and gives back a book: `book:update(notebook)`, `book:attach(buf)`, `book:close()`.

- `wire.lua` is pure. It works out what to say: whether a server asked for the notebook, each cell's version, and the one notification that takes what the server holds to what it should hold (one splice and the text that changed).
- `init.lua` holds the servers and does the sending. For each enabled config for the cells' filetype there is a second client, `<name>+notebook`, with the user's command and settings, its connection a proxy.
- A server that does not take the notebook is not given it, is stopped if it has no other, and is not started for that kind of notebook again.

**A cell's text has one source at a time.** With no buffer it is the text the app gives. Once the cell has a buffer the buffer speaks for it: Neovim's own `didOpen` and `didChange` become changes to the notebook, with Neovim's version, and the app's text for that cell is not read. This is so that order holds. Neovim sends a buffer's pending change before any request about it, so a hover or a completion is never answered from older text than the user sees. Sending the app's text for an open cell instead would race those requests.

**Diagnostics come one way: pushed.** The layer tells each server the client cannot pull, whatever Neovim can do, and hides a server's offer to be pulled from Neovim. ty, ruff and pyrefly were each tried: told so, each pushes for every cell of the notebook, on open and after a change to any cell. What a server last said of a cell goes to the app, and goes on to Neovim only for a cell with a buffer (Neovim would make a buffer for any name it is sent); a cell that gains a buffer is handed what was already said.

The first version let Neovim pull as well. That needed a rule for a server that both pushes and answers (ty: show which?), a request to Neovim to pull again after any change no buffer made, and it behaved differently on stable, which pulls only for a buffer on screen. A server that only answers pulls showed nothing on the notebook. One path has none of these. What it costs: a server that never pushes shows nothing. None is known.

**In the loop.** What a server says of a cell is a message (`diagnosed_cell`), kept in the model by server and cell. The view places it in the cell's source, by what the server counts positions in, with the code that places marimo's own. `ui/diagnostics.lua` draws both on the notebook, each source under a namespace of its own. In a cell's own buffer Neovim's client shows a server's findings, under the client's namespace, where a code action looks for them.

**The app** derives the notebook value in the view (`Frame.document`): text from a draft where there is one, and the reading order from the analysis: each cell after its `parents`, otherwise as shown (no analysis, a cell the analysis does not know, around a cycle). The notebook is named by its file's URI where it has one.

**`ui/lsp.lua`** keeps the notebook open on the servers to match the frame: it opens it, gives the layer the document when it changes and each cell's buffer, and closes and opens it again when the kernel's Python changes.

Nothing is held while the host catches up. Text reaches the server as it is typed; the order follows when the host has analysed it. For that moment a name just used may be reported as undefined. The user asked that it feel snappy.

### Per server

What is particular to a server is in one place, the config's `language_servers`, by the name of the server's config:

- `python`: the settings that tell it which Python the kernel runs in. LSP has no word for it. ty (`ty.configuration.environment.python`) and pyrefly (`python.pythonPath`) are there, both tried.
- `fileless`: give it the notebook under its `marimo://` name. See below; ty.

A server not named is used as it is. `language_servers = false` gives cells to none, and then no code is run in the kernel on their account.

### The kernel's Python

A server should read the packages the code imports. The host has no word for which Python a kernel runs in (its `Runtime` says only marimo's version), so when a kernel is ready the plugin asks it, once, with a line of code run outside any cell (`runtime.execute`): `sys.prefix`, `sys.executable` and the machine's name, printed after a mark and read from the console record of an execution that has no cell.

The Python is used only if a server here can read it. That is decided in the loop: when the kernel has answered, an effect looks for the prefix on this machine (`Cmd.locate`) and says this machine's name, and `update` compares. A kernel on another machine, or a prefix that is not here, leaves the servers to find a Python themselves and the user is told why, once. The view gives `Frame.python` only for a Python that passed.

ty reads the setting when it starts and not after (a later `workspace/didChangeConfiguration` changed nothing in 1.0.0). So each set of settings has servers of its own: when the kernel's Python becomes known or changes, the notebook is closed on its servers and opened on servers started for that one, and the cells' buffers move with it. With a kernel already running at attach, that is two starts.

### What the editor does for a server's answers

A language server sends the user to other documents, and Neovim puts whatever it is sent to in the current window. In a cell that is the cell's frame. `ui/jumps.lua` has the rules, and its header the reasons:

- **A buffer that is not the cell's lands in the frame.** `'winfixbuf'` would refuse the jump outright, so the buffer is let in and moved a tick later. `:edit`, Ctrl-^ and `:bnext` in a cell go the same way.
- **Another cell** opens in the editor. The window is the same one, so its tag stack and jumplist lead back.
- **Anything else** takes the notebook's window and the editor closes. Before it goes, the notebook is put on that window's jumplist, and on its tag stack when the jump was one a tag stack records, so Ctrl-O and Ctrl-T show the notebook again. Showing the notebook again after such a jump opens the cell where the user was in it. Where that was is read from the cell's buffer, which remembers the cursor it was left at (the `"` mark).
- **The notebook stays attached while away.** A clean notebook otherwise detaches when it leaves its last window. (Claude chose this over opening the file in a split; the user has not said.)
- **A cell with no buffer.** A jump goes to one, and a rename edits every cell that uses the name. Neovim makes a buffer for the name, and a `BufReadCmd` makes that buffer the cell's own, as if the cell had been opened.
- **A popup in a short cell** (`ui/popup.lua`). Neovim fits a hover or a diagnostic float inside the window the cursor is in, and a cell's window is as tall as its source: in a cell of one line there is no room and opening fails. `vim.lsp.util.make_floating_popup_options` is wrapped to fit the popup to the screen when the cursor is in a cell. This replaces a function of Neovim's, for want of a setting.

The first version put the cell's own tag-stack entry on the notebook's window, so Ctrl-T showed the cell's buffer there, and a watcher swapped it for the notebook. An entry that names the notebook needs neither.

### The address a server is given for the notebook

A server is told the notebook is the file it is saved in (`file://…/nb.py`), which ruff needs: under any other address it says nothing. ty is the exception, marked `fileless` in the config, and is given the notebook's `marimo://` name.

ty renames nothing whose definition is in a file it does not count as part of the project (`can_rename` in its `ty_ide/src/rename.rs`), and a cell's file is the notebook's. A notebook git ignores, by `.gitignore` or `.git/info/exclude`, is not part of the project; neither is one whose file ty has not seen on disk. In either, every rename in every cell was answered with nothing, and Neovim said "Nothing to rename". A document with no file ty always counts. Tried with ty 1.0.0, both ways: hover, definition, references and diagnostics answer the same under either address, and rename works under the `marimo://` one whatever git says of the file.

The other way tried, ty's `src.respect-ignore-files = false`, also works. It was not taken: it makes every ignored file part of the project, so a rename could edit them, and it does nothing for a file ty has not seen.

Not looked at: ty's per-file `overrides` in a project's config, which match on a path, cannot match a notebook with no file.

ty still refuses two renames, in a cell as in a file: a module's name where it is imported, and a name defined outside the project.

### Servers tried

| server | takes these notebooks | kernel's Python |
| --- | --- | --- |
| ty 1.0.0 | yes; reorder, edits, added and removed cells all tried; given the `marimo://` name, or it will not rename in an ignored file | yes, at start only |
| ruff 0.17.6 | yes, under a file URI | not needed |
| pyrefly 1.5.2 | yes; rename across cells tried inside Neovim | set; resolving from it not tried inside Neovim |
| pylsp 1.15, jedi-language-server 0.20, zuban 0.11 | offer it; not tried further | no setting given |
| basedpyright 1.40 | offers it for `jupyter-notebook` only, and said nothing of a cell even so | no |
| pyright | does not | |

### Not solved

- Cell-private `_` names are local to a cell in marimo and shared in a notebook server, which misses errors marimo would raise.
- A server that never pushes diagnostics, even told the client cannot pull, shows none. None is known.
- A server that dies is not started again until the notebook is opened on its servers again.
- A list of references that names a cell with no buffer (a quickfix list, a picker) is untried.
- A rename makes a hidden buffer, and a draft, for every cell it touches. They stay, as an opened cell's do.
- The question put to the kernel waits its turn behind a running cell, and other clients of the host may see it as a scratch run.
- The same-machine test is by name. Two machines with one name and one path would pass it.
- A notebook left by a jump and never returned to stays attached until its buffer is wiped.
- A change of display order alone restarts nothing and reorders nothing unless the dependencies change, which is right, but a host that sends no `parents` gives display order and false errors.

## Open questions

1. What "register" means for host launch. The plan assumes it is the host
   publishing its discovery record.
2. Whether generic HTML-to-text projection in Lua is acceptable, with marimo's
   custom elements left as gaps.
