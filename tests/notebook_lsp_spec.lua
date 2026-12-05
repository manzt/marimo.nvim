-- The notebook layer: what it works out to say to a server, and what
-- passes between Neovim's own client and a language server made up in this
-- process.
local t = require("helpers")
local layer = require("marimo.lib.notebook_lsp")
local wire = require("marimo.lib.notebook_lsp.wire")
local api = vim.api

local takes_notebooks = { notebookSelector = { { cells = { { language = "python" } } } }, save = false }
local count = 0

--- A language server that records what it is sent and says of itself what
--- it is given to say. It is enabled for a filetype of its own, as a user
--- enables a server.
---@param capabilities table
local function server(capabilities)
  count = count + 1
  local self = { name = "made-up-" .. count, filetype = "nbtest" .. count, got = {} }
  vim.lsp.config(self.name, {
    filetypes = { self.filetype },
    cmd = function(dispatchers)
      self.dispatchers, self.starts = dispatchers, (self.starts or 0) + 1
      local closing = false
      local function exit()
        if closing then return end
        closing = true
        vim.schedule(function() dispatchers.on_exit(0, 0) end)
      end
      self.die = exit -- as a server that crashes does
      return {
        request = function(method, params, callback)
          self.got[#self.got + 1] = { method, params }
          if method == "initialize" then
            self.asked = params.capabilities
            callback(nil, { capabilities = vim.deepcopy(capabilities) })
          elseif method == "textDocument/diagnostic" then
            callback(nil, { kind = "full", items = {} })
          else
            callback(nil, vim.NIL)
          end
          return true, #self.got
        end,
        notify = function(method, params)
          self.got[#self.got + 1] = { method, params }
          if method == "exit" then exit() end
          return true
        end,
        is_closing = function() return closing end,
        terminate = exit,
      }
    end,
  })
  vim.lsp.enable(self.name)
  --- What it was sent under a method, oldest first.
  function self.sent(method)
    local out = {}
    for _, item in ipairs(self.got) do
      if item[1] == method then out[#out + 1] = item[2] end
    end
    return out
  end
  function self.wait(method, n)
    local ok = vim.wait(2000, function() return #self.sent(method) >= (n or 1) end, 5)
    if not ok then error(("the server was not sent %s (%d of %d)"):format(method, #self.sent(method), n or 1), 2) end
    return self.sent(method)[n or 1]
  end
  function self.client() return vim.lsp.get_clients({ name = self.name .. layer.suffix })[1] end
  --- Say something of a cell, as a server pushes it.
  function self.push(id, ...)
    local found = {}
    for _, message in ipairs({ ... }) do
      found[#found + 1] = { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 1 } }, message = message }
    end
    self.dispatchers.notification("textDocument/publishDiagnostics", { uri = "marimo://host/n1/cell/" .. id .. ".py", diagnostics = found })
  end
  function self.done()
    for _, book in ipairs(self.books or {}) do
      book:close()
    end
    vim.lsp.enable(self.name, false)
    vim.wait(2000, function() return self.client() == nil end, 5)
    for key in pairs(layer.refused) do
      if key:find(self.name, 1, true) then layer.refused[key] = nil end
    end
  end
  --- Open a notebook on it, to be closed when the test is done with the server.
  function self.open(book, opts)
    local opened = layer.open(book, vim.tbl_extend("keep", opts or {}, { filetype = self.filetype, root = "/work" }))
    self.books = self.books or {}
    self.books[#self.books + 1] = opened
    return opened
  end
  return self
end

local function cell(id, text, language) return { uri = "marimo://host/n1/cell/" .. id .. ".py", language = language or "python", text = text } end
local function notebook(cells) return { uri = "file:///work/nb.py", type = "marimo-notebook", cells = cells } end

--- A buffer named as a cell's document is, holding `text`.
local function buffer(id, text, filetype)
  local buf = api.nvim_create_buf(false, false)
  vim.bo[buf].buftype = "acwrite"
  api.nvim_buf_set_name(buf, cell(id, "").uri)
  api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))
  vim.bo[buf].filetype = filetype
  return buf
end

local function uris(list) return vim.tbl_map(function(item) return (item.uri or item.document):match("([^/]+)%.py$") end, list) end
local function messages(list) return vim.tbl_map(function(item) return item.message end, list or {}) end
local function settle() vim.wait(80, function() return false end, 5) end

--- Cells as a server holds them, all at version 1.
local function held(...)
  local out = {}
  for _, pair in ipairs({ ... }) do
    out[#out + 1] = { uri = cell(pair[1], "").uri, language = "python", text = pair[2], version = pair[3] or 1 }
  end
  return out
end

return {
  -- What to say ----------------------------------------------------------------

  ["a cell keeps the version it comes with, and otherwise counts its own changes from one"] = function()
    local old = held({ "a", "1", 3 }, { "b", "2", 3 })
    local now = wire.versioned(old, { cell("a", "1"), cell("b", "two"), cell("c", "3"), vim.tbl_extend("force", cell("d", "4"), { version = 57 }) })
    t.eq({ 3, 4, 1, 57 }, vim.tbl_map(function(each) return each.version end, now), "unchanged, changed, new, and a buffer's")
  end,

  ["a change is one splice and the text that differs, and the same notebook is no change"] = function()
    local nb = "file:///work/nb.py"
    local old = held({ "a", "1" }, { "b", "2" }, { "c", "3" }, { "d", "4" })
    t.eq(nil, wire.change(nb, 2, old, held({ "a", "1" }, { "b", "2" }, { "c", "3" }, { "d", "4" })))
    -- c and d change places, and d's text changes.
    local moved = wire.change(nb, 2, old, held({ "a", "1" }, { "b", "2" }, { "d", "four", 2 }, { "c", "3" }))
    t.eq({ uri = nb, version = 2 }, moved.notebookDocument)
    t.eq({ 2, 2, { "d", "c" } }, { moved.change.cells.structure.array.start, moved.change.cells.structure.array.deleteCount, uris(moved.change.cells.structure.array.cells) })
    t.eq({ nil, nil }, { moved.change.cells.structure.didOpen, moved.change.cells.structure.didClose }, "a cell that moves is neither opened nor closed")
    t.eq({ { document = { uri = cell("d", "").uri, version = 2 }, changes = { { text = "four" } } } }, moved.change.cells.textContent)
    -- b goes, e comes.
    local swapped = wire.change(nb, 2, old, held({ "a", "1" }, { "e", "5" }, { "c", "3" }, { "d", "4" })).change.cells
    t.eq({ 1, 1, { "e" }, { "e" }, { "b" } }, { swapped.structure.array.start, swapped.structure.array.deleteCount, uris(swapped.structure.array.cells), uris(swapped.structure.didOpen), uris(swapped.structure.didClose) })
    t.eq(nil, swapped.textContent)
    -- Text alone: no splice. A version alone is also a change, for Neovim checks a server's edit against it.
    local typed = wire.change(nb, 2, old, held({ "a", "1" }, { "b", "2", 9 }, { "c", "3" }, { "d", "4" })).change.cells
    t.eq({ nil, 9 }, { typed.structure, typed.textContent[1].document.version })
  end,

  ["a server is asked for a notebook by its type, its address and its cells' languages"] = function()
    local python = { notebookSelector = { { notebook = { notebookType = "marimo-notebook", scheme = "file" }, cells = { { language = "python" } } } } }
    local takes = wire.takes(python, "marimo-notebook", "file:///work/nb.py")
    t.eq({ true, false }, { takes({ language = "python" }), takes({ language = "markdown" }) })
    t.eq(nil, wire.takes(python, "marimo-notebook", "marimo://host/n1"), "another scheme")
    t.eq(nil, wire.takes(python, "jupyter-notebook", "file:///work/nb.py"), "another kind of notebook")
    t.eq(true, wire.takes({ notebookSelector = { { notebook = "marimo-notebook" } } }, "marimo-notebook", "marimo://host/n1")({ language = "sql" }), "every cell, when none are named")
  end,

  -- Between Neovim and a server ------------------------------------------------------

  ["a notebook is opened on a server that takes notebooks, its cells in the order given"] = function()
    local s = server({ notebookDocumentSync = takes_notebooks })
    local book = s.open(notebook({ cell("b", "x = 1"), cell("a", "y = x"), cell("m", "# words", "markdown") }))
    local opened = s.wait("notebookDocument/didOpen")
    t.eq({ uri = "file:///work/nb.py", notebookType = "marimo-notebook", version = 1 }, { uri = opened.notebookDocument.uri, notebookType = opened.notebookDocument.notebookType, version = opened.notebookDocument.version })
    t.eq({ "b", "a" }, uris(opened.notebookDocument.cells), "the cells it asked for, in the order given")
    t.eq({ { "python", "x = 1" }, { "python", "y = x" } }, vim.tbl_map(function(doc) return { doc.languageId, doc.text } end, opened.cellTextDocuments))
    t.eq(s.name .. layer.suffix, s.client().name, "under a name of its own")
    book:update(notebook({ cell("a", "y = x"), cell("b", "x = 1") }))
    t.eq({ "a", "b" }, uris(s.wait("notebookDocument/didChange").change.cells.structure.array.cells))
    book:close()
    t.eq({ "a", "b" }, uris(s.wait("notebookDocument/didClose").cellTextDocuments))
    vim.wait(2000, function() return s.client() == nil end, 5)
    t.eq(nil, s.client(), "a server left with no notebook is stopped")
    s.done()
  end,

  ["the server is told the client speaks notebooks and cannot pull diagnostics, so that it pushes them"] = function()
    local s = server({ notebookDocumentSync = takes_notebooks, diagnosticProvider = { interFileDependencies = true, workspaceDiagnostics = false } })
    s.open(notebook({ cell("a", "x = 1") }))
    s.wait("notebookDocument/didOpen")
    t.eq({ synchronization = { dynamicRegistration = false, executionSummarySupport = false } }, s.asked.notebookDocument)
    t.eq({ nil, nil }, { s.asked.textDocument.diagnostic, s.asked.workspace.diagnostics })
    -- Nor does Neovim ask one that offers to be asked: each finding would show twice.
    local buf = buffer("a", "x = 1", s.filetype)
    api.nvim_win_set_buf(0, buf)
    s.books[1]:attach(buf)
    s.wait("notebookDocument/didChange")
    settle()
    t.eq({ false, 0 }, { s.client():supports_method("textDocument/diagnostic"), #s.sent("textDocument/diagnostic") })
    vim.cmd("enew")
    api.nvim_buf_delete(buf, { force = true })
    s.done()
  end,

  ["a cell's buffer speaks for the cell, and reaches the server as part of the notebook, never as a file"] = function()
    local s = server({ notebookDocumentSync = takes_notebooks, textDocumentSync = { openClose = true, change = 2 } })
    local book = s.open(notebook({ cell("a", "x = 1"), cell("b", "y = x") }))
    s.wait("notebookDocument/didOpen")
    local buf = buffer("b", "y = x", s.filetype)
    book:attach(buf)
    -- Neovim's version of the buffer becomes the cell's, since Neovim checks a server's edits against it.
    local taken = s.wait("notebookDocument/didChange").change.cells.textContent[1]
    -- (Neovim ends a buffer's text with a line break.)
    t.eq({ cell("b", "").uri, "y = x\n", true }, { taken.document.uri, taken.changes[1].text, taken.document.version == vim.lsp.util.buf_versions[buf] })
    api.nvim_buf_set_lines(buf, 0, -1, false, { "y = x + 1", "y" })
    local typed = s.wait("notebookDocument/didChange", 2)
    t.eq({ { text = "y = x + 1\ny\n" } }, typed.change.cells.textContent[1].changes, "the whole text, whatever the server asked for")
    t.eq(nil, typed.change.cells.structure)
    -- The caller's text for the cell is not read while the buffer is there.
    book:update(notebook({ cell("a", "x = 1"), cell("b", "y = x  # as the host has it") }))
    settle()
    t.eq(2, #s.sent("notebookDocument/didChange"))
    api.nvim_buf_delete(buf, { force = true })
    local left = s.wait("notebookDocument/didChange", 3)
    t.eq({ { text = "y = x  # as the host has it" } }, left.change.cells.textContent[1].changes, "until the buffer goes")
    t.eq({ 0, 0, 0 }, { #s.sent("textDocument/didOpen"), #s.sent("textDocument/didChange"), #s.sent("textDocument/didClose") })
    s.done()
  end,

  ["cell reports reach the notebook even when buffer diagnostics are disabled"] = function()
    local s = server({ notebookDocumentSync = takes_notebooks })
    local said = {}
    local book = s.open(notebook({ cell("a", "x = 1"), cell("b", "y = x"), cell("c", "z = y") }), {
      on_diagnostics = function(name, uri, found, encoding) said[#said + 1] = { name == s.name, uri:match("([^/]+)%.py$"), messages(found), encoding } end,
    })
    s.wait("notebookDocument/didOpen")
    local b = buffer("b", "y = x", s.filetype)
    book:attach(b)
    s.wait("notebookDocument/didChange")
    s.push("a", "about a")
    s.push("b", "about b")
    settle()
    t.eq({ { true, "a", { "about a" }, "utf-16" }, { true, "b", { "about b" }, "utf-16" } }, said)
    t.eq({ "about b" }, messages(vim.diagnostic.get(b)))
    book:set_diagnostics_enabled(b, false)
    s.push("b", "updated while hidden")
    settle()
    t.eq({}, messages(vim.diagnostic.get(b)))
    t.eq({ true, "b", { "updated while hidden" }, "utf-16" }, said[#said])
    book:set_diagnostics_enabled(b, true)
    settle()
    t.eq({ "updated while hidden" }, messages(vim.diagnostic.get(b)))
    t.eq(-1, vim.fn.bufnr(cell("a", "").uri), "Neovim would have made a buffer for the name")
    -- A cell that gains a buffer: Neovim is handed what the server already said of it.
    local a = buffer("a", "x = 1", s.filetype)
    book:attach(a)
    vim.wait(1000, function() return #vim.diagnostic.get(a) > 0 end, 5)
    t.eq({ "about a" }, messages(vim.diagnostic.get(a)))
    -- A cell that leaves the notebook takes what was said of it along.
    said = {}
    s.push("c", "about c")
    book:update(notebook({ cell("a", "x = 1"), cell("b", "y = x") }))
    t.eq({ { true, "c", { "about c" }, "utf-16" }, { true, "c", {}, "utf-16" } }, said)
    -- And when the server dies, nothing it said stands.
    said = {}
    s.die()
    vim.wait(1000, function() return #said >= 2 end, 5)
    table.sort(said, function(x, y) return x[2] < y[2] end)
    t.eq({ { true, "a", {}, "utf-16" }, { true, "b", {}, "utf-16" } }, said)
    api.nvim_buf_delete(a, { force = true })
    api.nvim_buf_delete(b, { force = true })
    s.done()
  end,

  ["native restart reopens shared notebooks and keeps the hidden editor attached"] = function()
    local s = server({ notebookDocumentSync = takes_notebooks })
    local initialized = {}
    vim.lsp.config(s.name, { on_init = function(client) initialized[#initialized + 1] = client.id end })
    local peer = server({ notebookDocumentSync = takes_notebooks })
    vim.lsp.config(peer.name, { filetypes = { s.filetype } })
    local book = s.open(notebook({ cell("a", "saved") }))
    local other = notebook({ cell("b", "other") })
    other.uri = "file:///work/other.py"
    s.open(other)
    s.wait("notebookDocument/didOpen", 2)
    peer.wait("notebookDocument/didOpen", 2)
    local buf = buffer("a", "draft", s.filetype)
    book:attach(buf, false)
    s.wait("notebookDocument/didChange")
    vim.cmd("lsp restart " .. s.client().name)

    local reopened = { s.wait("notebookDocument/didOpen", 3), s.wait("notebookDocument/didOpen", 4) }
    t.eq({ book.notebook.uri, other.uri }, vim.tbl_map(function(msg) return msg.notebookDocument.uri end, reopened))
    local edit = s.wait("notebookDocument/didChange", 2).change.cells.textContent[1]
    t.eq({ "draft\n", vim.lsp.util.buf_versions[buf] }, { edit.changes[1].text, edit.document.version })
    t.eq(2, #initialized, "the user’s on_init runs for each client")
    t.eq({ 2, 1, 2 }, { s.starts, peer.starts, #peer.sent("notebookDocument/didOpen") })
    s.push("a", "about the draft")
    settle()
    t.eq({}, messages(vim.diagnostic.get(buf)), "the editor was hidden before the crash")
    book:set_diagnostics_enabled(buf, true)
    vim.wait(1000, function() return #vim.diagnostic.get(buf) > 0 end, 5)
    t.eq({ "about the draft" }, messages(vim.diagnostic.get(buf)))

    s.die()
    settle()
    t.eq(2, s.starts, "a crash leaves the client stopped")
    t.eq(nil, s.client())
    api.nvim_buf_delete(buf, { force = true })
    s.done()
    peer.done()
  end,

  ["a notebook closed during server exit stays closed"] = function()
    local s = server({ notebookDocumentSync = takes_notebooks })
    local book
    vim.lsp.config(s.name, { on_exit = function() book:close() end })
    book = s.open(notebook({ cell("a", "x") }))
    s.wait("notebookDocument/didOpen")
    s.die()
    settle()
    t.eq(1, s.starts)
    t.eq({}, book.entries)
    s.done()
  end,

  ["opening another notebook leaves an explicitly stopped notebook detached"] = function()
    local s = server({ notebookDocumentSync = takes_notebooks })
    s.open(notebook({ cell("a", "x") }))
    s.wait("notebookDocument/didOpen")
    vim.cmd("lsp stop " .. s.client().name)
    settle()
    t.eq(1, s.starts)
    t.eq(nil, s.client())

    local other = notebook({ cell("b", "y") })
    other.uri = "file:///work/new.py"
    s.open(other)
    t.eq(other.uri, s.wait("notebookDocument/didOpen", 2).notebookDocument.uri)
    t.eq(2, #s.sent("notebookDocument/didOpen"))
    s.done()
  end,

  ["native restart keeps clients with different kernel settings separate in one workspace"] = function()
    local s = server({ notebookDocumentSync = takes_notebooks })
    vim.lsp.config(s.name, { settings = { made = { level = "strict" } } })
    local function open(id, python)
      local doc = notebook({ cell(id, "x = 1") })
      doc.uri = "file:///work/" .. id .. ".py"
      return s.open(doc, { server = function() return { settings = { made = { python = python, level = "loose" } } } end })
    end
    local one = open("a", "/envs/one")
    s.wait("notebookDocument/didOpen")
    t.eq({ made = { level = "strict", python = "/envs/one" } }, s.client().settings, "the user's own setting wins")
    local same = open("b", "/envs/one")
    s.wait("notebookDocument/didOpen", 2)
    t.eq(1, s.starts)
    same:close()

    local two = open("b", "/envs/two")
    s.wait("notebookDocument/didOpen", 3)
    local a, b = buffer("a", "x = 1", s.filetype), buffer("b", "x = 1", s.filetype)
    one:attach(a)
    two:attach(b)
    local other = vim.lsp.get_clients({ bufnr = b })[1]
    api.nvim_buf_call(a, function() vim.cmd("lsp restart") end)
    t.eq(one.notebook.uri, s.wait("notebookDocument/didOpen", 4).notebookDocument.uri)
    local restarted = vim.lsp.get_clients({ bufnr = a })[1]
    t.eq({ "/envs/one", "/envs/two", true }, { restarted.settings.made.python, other.settings.made.python, restarted.id ~= other.id })
    t.eq(other.id, vim.lsp.get_clients({ bufnr = b })[1].id)
    api.nvim_buf_delete(a, { force = true })
    api.nvim_buf_delete(b, { force = true })
    s.done()
  end,

  ["a server can be given an address of its own for the notebook, and hears of it under no other"] = function()
    local s = server({ notebookDocumentSync = { notebookSelector = { { notebook = { scheme = "marimo" }, cells = { { language = "python" } } } } } })
    local book = s.open(notebook({ cell("a", "x = 1") }), { server = function(name) return name == s.name and { address = "marimo://host/n1" } or nil end })
    t.eq("marimo://host/n1", s.wait("notebookDocument/didOpen").notebookDocument.uri, "and is asked whether it takes the notebook by that address")
    book:update(notebook({ cell("a", "x = 2") }))
    t.eq("marimo://host/n1", s.wait("notebookDocument/didChange").notebookDocument.uri)
    book:close()
    t.eq("marimo://host/n1", s.wait("notebookDocument/didClose").notebookDocument.uri)
    s.done()
  end,

  ["a server that does not take the notebook is given no cells, stopped, and not started for one like it again"] = function()
    local s = server({ textDocumentSync = { openClose = true, change = 2 }, hoverProvider = true })
    local nb = notebook({ cell("a", "x = 1"), cell("b", "y = x") })
    local book = s.open(nb)
    local buf = buffer("b", "y = x", s.filetype)
    book:attach(buf)
    s.wait("initialized")
    vim.wait(2000, function() return s.client() == nil end, 5)
    t.eq({ nil, 0, 0 }, { s.client(), #s.sent("notebookDocument/didOpen"), #s.sent("textDocument/didOpen") })
    book:close()
    s.open(nb)
    settle()
    t.eq(1, s.starts)
    api.nvim_buf_delete(buf, { force = true })
    s.done()
    -- Nor is one that takes notebooks of another kind only.
    local other = server({ notebookDocumentSync = { notebookSelector = { { notebook = { notebookType = "jupyter-notebook" }, cells = { { language = "python" } } } } } })
    other.open(nb)
    other.wait("initialized")
    vim.wait(2000, function() return other.client() == nil end, 5)
    t.eq({ nil, 0 }, { other.client(), #other.sent("notebookDocument/didOpen") })
    other.done()
  end,
}
