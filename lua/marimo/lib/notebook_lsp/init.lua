-- Notebook documents for the language servers the user already runs.
--
-- LSP has a notebook model: a notebook is a list of cell documents, and a
-- server reads them in the order the client gives. Neovim's client does not
-- speak it. It sends `textDocument/didOpen` for each buffer, one file at a
-- time. This module sits on the connection between Neovim's client and the
-- server and speaks it for Neovim.
--
-- It knows nothing of marimo or of any one server. The caller gives it a
-- notebook as data,
--
--   { uri, type, cells = { { uri, language, text }, ... } }
--
-- with the cells in the order the server should read them, and gets a book:
--
--   local book = M.open(notebook, opts)
--   book:update(notebook)   -- whenever it changes
--   book:attach(buf)        -- a buffer named as one of its cells is
--   book:close()
--
-- What to send a server is worked out in `wire.lua`, as data. This file
-- holds the servers and does the sending.
--
-- THE SERVERS. For each config the user has enabled for the notebook's
-- filetype there is a second client, under the config's name with
-- `M.suffix` added, with the user's command and settings. Notebooks under
-- one root with the same settings share it. Its connection is a proxy:
--
--   * `initialize` says the client speaks notebooks, and the answer says
--     whether the server takes them (`notebookDocumentSync`). A server that
--     does not take a notebook is not given it: a cell sent as a file of
--     its own would be reported full of names it never defined. One left
--     with no notebook is stopped.
--   * `initialize` also says the client cannot pull diagnostics, whatever
--     Neovim can do. See DIAGNOSTICS.
--
-- A CELL'S TEXT has one source at a time. With no buffer it is the text
-- the caller gives. Once Neovim opens a buffer for the cell, the buffer
-- speaks for it: Neovim's `textDocument/didOpen` and `didChange` for the
-- buffer become changes to the notebook, and the caller's text for that
-- cell is not read until the buffer closes. Neovim sends a buffer's pending
-- change before any request about it, so a server never answers a hover or
-- a completion from text older than what the user sees. The version sent
-- with a buffer's text is Neovim's, which Neovim checks a server's edit
-- against.
--
-- DIAGNOSTICS come one way: the server pushes them. A server told the
-- client cannot pull pushes for every cell of a notebook, after every
-- change, to any cell (ty, ruff and pyrefly were each tried). What it last
-- said of each cell is kept, and
--
--   * goes to the caller (`opts.on_diagnostics`), which has somewhere to
--     show a cell that has no buffer;
--   * goes on to Neovim when the cell has a buffer, and is handed to Neovim
--     when a cell gains one. For a cell with none it stops here: Neovim
--     would make a buffer for any name it is sent.
--
-- PER SERVER the caller may say (`opts.server`, by the config's name):
--
--   * settings to add to the user's own, such as which Python to read.
--     Servers differ in whether they take a change of settings while
--     running, so each set of settings has a server of its own; a notebook
--     moves to another by being closed and opened.
--   * the address to give the server for the notebook, when not the
--     notebook's own URI.

local wire = require("marimo.lib.notebook_lsp.wire")

local api = vim.api

-- Neovim 0.13 names this `vim.uri.from_buf` and marks the older name
-- deprecated; 0.12 has only the older one.
---@diagnostic disable-next-line: deprecated
local uri_of_buf = vim.uri and vim.uri.from_buf or vim.uri_from_bufnr

local M = {}

--- Added to a config's name to name its notebook client.
M.suffix = "+notebook"

---@class marimo.lsp.Cell
---@field uri string The name of the cell's document, and of its buffer when it has one.
---@field language string
---@field text string

---@class marimo.lsp.Notebook
---@field uri string
---@field type string The notebook type a server's selector is matched against.
---@field cells marimo.lsp.Cell[] In the order the server should read them.

---@class marimo.lsp.Options
---@field filetype string The filetype of the cells; the servers enabled for it are the ones used.
---@field path? string The notebook's file, to root servers by.
---@field root? string Its project, when no root marker says.
---@field server? fun(name: string): { settings?: table, address?: string }? What to add or change for one server.
---@field on_diagnostics? fun(server: string, cell: string, diagnostics: table[], encoding: string) A server said this of a cell: LSP diagnostics, with the encoding their positions count in. May be called at any time.

---@class marimo.lsp.Entry A notebook on one server.
---@field book marimo.lsp.Book
---@field address string The URI this server is given for the notebook.
---@field have? { version: integer, cells: marimo.lsp.Held[] } What the server was sent; nil until the notebook is open there.
---@field closing? boolean

---@class marimo.lsp.CellState What one server knows of a cell.
---@field entry marimo.lsp.Entry
---@field held? boolean The server has the cell, as part of the notebook.
---@field buf? integer The buffer attached for it.
---@field buffer? { text: string, version: integer } The buffer's text as Neovim last sent it.
---@field said? table[] The diagnostics the server last pushed for it.

---@class marimo.lsp.Connection A connection to a server, as a config's `cmd` gives it. Neovim 0.12 calls it `vim.lsp.rpc.PublicClient` and 0.13 `vim.lsp.rpc.Client`; this names only what is used of it.
---@field request fun(method: string, params: table?, callback: fun(err: table?, result: any), notify_reply_callback?: fun(message_id: integer)): boolean, integer?
---@field notify fun(method: string, params: any): boolean
---@field is_closing fun(): boolean
---@field terminate fun()

---@class marimo.lsp.Session One server process and what it holds.
---@field name string The config it was started from.
---@field key string
---@field client_id? integer
---@field rpc? marimo.lsp.Connection The server.
---@field client? vim.lsp.rpc.Dispatchers Neovim's client.
---@field sync? table|false The server's `notebookDocumentSync`; false when it offers none.
---@field ready boolean The server has been told `initialized`.
---@field closed boolean
---@field entries marimo.lsp.Entry[]
---@field cells table<string, marimo.lsp.CellState> By the cell's URI: every cell the server holds, and every cell with a buffer.

---@type table<string, marimo.lsp.Session>
M.sessions = {}

--- Servers that said they do not take a kind of notebook, so are not
--- started for one again.
---@type table<string, true>
M.refused = {}

---@param name string A config's.
---@param notebook marimo.lsp.Notebook
---@param address string
local function kind(name, notebook, address) return table.concat({ name, notebook.type, address:match("^(%a[%w+.-]*):") or "" }, "\n") end

--- Tell the caller, and Neovim if it has the cell open, what a server
--- says of a cell.
---@param session marimo.lsp.Session
---@param uri string
---@param cell marimo.lsp.CellState
---@param diagnostics table[]
local function say(session, uri, cell, diagnostics)
  cell.said = diagnostics
  local listen = cell.entry.book.opts.on_diagnostics
  if not listen then return end
  local client = session.client_id and vim.lsp.get_client_by_id(session.client_id)
  listen(session.name, uri, diagnostics, client and client.offset_encoding or "utf-16")
end

--- A cell is no longer part of what the server holds: what the server
--- said of it goes with it.
---@param session marimo.lsp.Session
---@param uri string
local function drop(session, uri)
  local cell = session.cells[uri]
  if cell.said and #cell.said > 0 then
    say(session, uri, cell, {})
    if cell.buffer and session.client then session.client.notification("textDocument/publishDiagnostics", { uri = uri, diagnostics = {} }) end
  end
  cell.said, cell.held = nil, false
  if not cell.buf then session.cells[uri] = nil end
end

--- Send the server whatever separates the notebook it holds from the one
--- wanted.
---@param session marimo.lsp.Session
---@param entry marimo.lsp.Entry
local function flush(session, entry)
  if not session.ready or session.closed or entry.closing then return end
  local notebook = entry.book.notebook
  local takes = session.sync and wire.takes(session.sync, notebook.type, entry.address)
  if not takes then return end

  local want = {}
  for _, cell in ipairs(notebook.cells) do
    if takes(cell) then
      local buffer = (session.cells[cell.uri] or {}).buffer
      want[#want + 1] = { uri = cell.uri, language = cell.language, text = buffer and buffer.text or cell.text, version = buffer and buffer.version }
    end
  end
  local have = entry.have
  local cells = wire.versioned(have and have.cells or {}, want)
  if not have then
    entry.have = { version = 1, cells = cells }
    session.rpc.notify("notebookDocument/didOpen", wire.open(entry.address, notebook.type, cells))
  else
    local change = wire.change(entry.address, have.version + 1, have.cells, cells)
    if not change then return end
    have.version, have.cells = have.version + 1, cells
    session.rpc.notify("notebookDocument/didChange", change)
  end

  local held = {}
  for _, cell in ipairs(cells) do
    held[cell.uri] = true
    session.cells[cell.uri] = session.cells[cell.uri] or { entry = entry }
    session.cells[cell.uri].held = true
  end
  for uri, cell in pairs(session.cells) do
    if cell.entry == entry and cell.held and not held[uri] then drop(session, uri) end
  end
end

--- Take a notebook off a server, without a word to the server.
---@param session marimo.lsp.Session
---@param entry marimo.lsp.Entry
local function release(session, entry)
  for index, each in ipairs(session.entries) do
    if each == entry then table.remove(session.entries, index) end
  end
  for uri, cell in pairs(session.cells) do
    if cell.entry == entry then session.cells[uri] = nil end
  end
  entry.book.entries[session] = nil
end

--- Stop a server that has no notebook left.
---@param session marimo.lsp.Session
local function stop(session)
  session.closed = true
  if M.sessions[session.key] == session then M.sessions[session.key] = nil end
  local function now()
    local client = session.client_id and vim.lsp.get_client_by_id(session.client_id)
    if client then client:stop() end
  end
  -- A server that answers inside `vim.lsp.start` is judged before the
  -- client has an id to stop it by.
  if session.client_id then now() else vim.schedule(now) end
end

--- Give a running server a notebook, if it takes that kind.
---@param session marimo.lsp.Session
---@param entry marimo.lsp.Entry
local function admit(session, entry)
  local notebook = entry.book.notebook
  if session.sync and wire.takes(session.sync, notebook.type, entry.address) then return flush(session, entry) end
  -- It would read each cell as a file. Better that it reads none.
  M.refused[kind(session.name, notebook, entry.address)] = true
  release(session, entry)
end

--- What Neovim says of a cell's buffer, as changes to the notebook.
---@type table<string, fun(session: marimo.lsp.Session, uri: string, cell: marimo.lsp.CellState, params: table)>
local from_buffer = {
  ["textDocument/didOpen"] = function(session, uri, cell, params)
    cell.buffer = { text = params.textDocument.text, version = params.textDocument.version }
    -- Neovim has only now met this document, and the server will not say
    -- again what it has already said of it.
    vim.schedule(function()
      if session.closed or not cell.buffer or not cell.said or session.cells[uri] ~= cell then return end
      session.client.notification("textDocument/publishDiagnostics", { uri = uri, diagnostics = cell.said })
    end)
  end,
  ["textDocument/didChange"] = function(_, _, cell, params)
    local change = params.contentChanges[#params.contentChanges]
    assert(change and change.range == nil, "a cell's change should carry its whole text")
    cell.buffer = { text = change.text, version = params.textDocument.version }
  end,
  ["textDocument/didClose"] = function(session, uri, cell)
    cell.buffer, cell.buf = nil, nil
    if not cell.held then session.cells[uri] = nil end
  end,
}

--- Stand between Neovim's client and a server's connection.
---@param session marimo.lsp.Session
---@param inner string[]|fun(dispatchers: vim.lsp.rpc.Dispatchers, config: vim.lsp.ClientConfig): marimo.lsp.Connection The user's command.
---@return fun(dispatchers: vim.lsp.rpc.Dispatchers, config: vim.lsp.ClientConfig): marimo.lsp.Connection
local function proxy(session, inner)
  return function(dispatchers, config)
    -- From the server.
    local ours = vim.tbl_extend("force", {}, dispatchers)
    ours.notification = function(method, params)
      local cell = method == "textDocument/publishDiagnostics" and type(params) == "table" and session.cells[params.uri]
      if cell then
        say(session, params.uri, cell, params.diagnostics or {})
        if not cell.buffer then return end
      end
      return dispatchers.notification(method, params)
    end
    ours.on_exit = function(...)
      -- If it died with notebooks on it, what it said of them is no longer so.
      session.closed = true
      if M.sessions[session.key] == session then M.sessions[session.key] = nil end
      for _, entry in ipairs(vim.list_slice(session.entries)) do
        for uri, cell in pairs(session.cells) do
          if cell.entry == entry and cell.said and #cell.said > 0 then say(session, uri, cell, {}) end
        end
        release(session, entry)
      end
      return dispatchers.on_exit(...)
    end

    local rpc ---@type marimo.lsp.Connection
    if type(inner) == "function" then
      rpc = inner(ours, config)
    else
      rpc = vim.lsp.rpc.start(inner, ours, { cwd = config.cmd_cwd or config.root_dir, env = config.cmd_env, detached = config.detached }) --[[@as marimo.lsp.Connection]]
    end
    session.rpc, session.client = rpc, dispatchers

    -- To the server.
    return {
      request = function(method, params, callback, notify_reply)
        if method == "initialize" then
          params = vim.deepcopy(params)
          local can = params.capabilities or {}
          params.capabilities = can
          can.notebookDocument = { synchronization = { dynamicRegistration = false, executionSummarySupport = false } }
          -- So that the server pushes diagnostics, for every cell.
          if can.textDocument then can.textDocument.diagnostic = nil end
          if can.workspace then can.workspace.diagnostics = nil end
          local answer = callback
          callback = function(err, result)
            local offered = type(result) == "table" and type(result.capabilities) == "table" and result.capabilities
            session.sync = offered and type(offered.notebookDocumentSync) == "table" and offered.notebookDocumentSync or false
            if offered then
              offered.diagnosticProvider = nil -- or Neovim would ask as well, and show each twice
              -- The whole text on each change: a cell is small, and nothing
              -- here then has to replay Neovim's edits to know what a buffer holds.
              if session.sync then offered.textDocumentSync = { openClose = true, change = 1 } end
            end
            return answer(err, result)
          end
        end
        return rpc.request(method, params, callback, notify_reply)
      end,
      notify = function(method, params)
        local uri = type(params) == "table" and type(params.textDocument) == "table" and params.textDocument.uri
        local cell = uri and session.cells[uri]
        if uri and cell and cell.buf and method:find("^textDocument/") then
          -- A cell's buffer: it reaches the server as part of the notebook, never as a file.
          local handle = from_buffer[method]
          if handle then
            handle(session, uri, cell, params)
            flush(session, cell.entry)
          end
          return true
        end
        local sent = rpc.notify(method, params)
        if method == "initialized" then
          session.ready = true
          for _, entry in ipairs(vim.list_slice(session.entries)) do
            admit(session, entry)
          end
          if #session.entries == 0 then stop(session) end
        end
        return sent
      end,
      is_closing = function() return rpc.is_closing() end,
      terminate = function() return rpc.terminate() end,
    }
  end
end

--- Where a server for this notebook should be rooted.
---@param config vim.lsp.Config
---@param opts marimo.lsp.Options
---@return string? root Nil when there is none to be had: no file, no project, and no working directory.
local function root_of(config, opts)
  local found = opts.path and config.root_markers and vim.fs.root(opts.path, config.root_markers)
  return found or opts.root or (opts.path and vim.fs.dirname(opts.path)) or vim.uv.cwd()
end

---@class marimo.lsp.Book A notebook, open on the servers that take it.
---@field notebook marimo.lsp.Notebook As last given.
---@field opts marimo.lsp.Options
---@field entries table<marimo.lsp.Session, marimo.lsp.Entry>
local Book = {}
Book.__index = Book

--- Open a notebook on every server the user has enabled for its filetype,
--- starting the ones not yet running.
---@param notebook marimo.lsp.Notebook
---@param opts marimo.lsp.Options
---@return marimo.lsp.Book
function M.open(notebook, opts)
  local book = setmetatable({ notebook = notebook, opts = opts, entries = {} }, Book)
  for _, config in ipairs(vim.lsp.get_configs({ enabled = true, filetype = opts.filetype })) do
    local name = config.name
    local server = name and opts.server and opts.server(name) or {}
    local address = server.address or notebook.uri
    if name and config.cmd and not M.refused[kind(name, notebook, address)] then
      local root = root_of(config, opts)
      local key = table.concat({ name, root or "", server.settings and vim.inspect(server.settings) or "" }, "\n")
      local session, entry = M.sessions[key], { book = book, address = address }
      local running = session ~= nil
      if not session then
        session = { name = name, key = key, ready = false, closed = false, entries = {}, cells = {} }
        M.sessions[key] = session
      end
      -- Before the server starts: one in this process answers at once, and
      -- is judged by whether it takes the notebooks it was started for.
      session.entries[#session.entries + 1] = entry
      book.entries[session] = entry
      if running then
        if session.ready then admit(session, entry) end
      else
        local own = vim.deepcopy(config)
        own.name = name .. M.suffix
        own.cmd = proxy(session, config.cmd)
        own.root_dir, own.root_markers, own.workspace_folders = root, nil, nil
        -- What the user set themselves stays as they set it.
        if server.settings then own.settings = vim.tbl_deep_extend("keep", own.settings or {}, server.settings) end
        session.client_id = vim.lsp.start(own, { attach = false, reuse_client = function() return false end })
        if not session.client_id and M.sessions[key] == session then
          M.sessions[key] = nil
          release(session, entry)
        end
      end
    end
  end
  return book
end

--- Say what the notebook now holds.
---@param notebook marimo.lsp.Notebook
function Book:update(notebook)
  self.notebook = notebook
  for session, entry in pairs(self.entries) do
    flush(session, entry)
  end
end

--- Give a cell's buffer to the notebook's servers. The buffer's name is
--- the cell's URI.
---@param buf integer
function Book:attach(buf)
  local uri = uri_of_buf(buf)
  for session, entry in pairs(self.entries) do
    local cell = session.cells[uri] or { entry = entry }
    session.cells[uri], cell.buf = cell, buf
    vim.lsp.buf_attach_client(buf, session.client_id)
  end
end

--- Close the notebook on its servers, and stop a server left with none.
function Book:close()
  for session, entry in pairs(self.entries) do
    entry.closing = true
    -- Its cells' buffers first, or Neovim goes on asking a server that is
    -- shutting down about them.
    for _, cell in pairs(session.cells) do
      if cell.entry == entry and cell.buf and api.nvim_buf_is_valid(cell.buf) and session.client_id then
        pcall(vim.lsp.buf_detach_client, cell.buf, session.client_id)
      end
    end
    if entry.have and session.ready and not session.closed then session.rpc.notify("notebookDocument/didClose", wire.close(entry.address, entry.have.cells)) end
    release(session, entry)
    if #session.entries == 0 then stop(session) end
  end
end

return M
