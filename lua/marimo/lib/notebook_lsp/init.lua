-- Adapt Neovim's per-buffer LSP client to notebook document sync.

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
---@field on_diagnostics? fun(server: string, cell_uri: string, diagnostics: lsp.Diagnostic[], position_encoding: string) Receives the full report for a cell. An empty list clears the previous report.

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
---@field diagnostics? lsp.Diagnostic[] Latest report from this server. An empty list clears earlier diagnostics.
---@field diagnostics_enabled? boolean Whether Neovim publishes this server's diagnostics in the attached cell buffer.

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
---@field retry_after? number Earliest monotonic time (ms) for another automatic restart.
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

--- Save the latest report for the cell and deliver it to the notebook callback.
---@param session marimo.lsp.Session
---@param uri string
---@param cell marimo.lsp.CellState
---@param diagnostics lsp.Diagnostic[]
local function record_diagnostics(session, uri, cell, diagnostics)
  cell.diagnostics = diagnostics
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
  if cell.diagnostics and #cell.diagnostics > 0 then
    record_diagnostics(session, uri, cell, {})
    if cell.buffer and session.client then session.client.notification("textDocument/publishDiagnostics", { uri = uri, diagnostics = {} }) end
  end
  cell.diagnostics, cell.held = nil, false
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
      -- Neovim flushes pending buffer edits before hover and completion requests.
      -- Keep its text and version together so it can apply edits from the server.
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
    -- The server may have diagnosed this cell before Neovim attached its buffer.
    -- Once the buffer opens, publish the report the server already sent.
    vim.schedule(function()
      if session.closed or not cell.buffer or not cell.diagnostics_enabled or not cell.diagnostics or session.cells[uri] ~= cell then return end
      session.client.notification("textDocument/publishDiagnostics", { uri = uri, diagnostics = cell.diagnostics })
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
---@param reconnect fun(entry: marimo.lsp.Entry)
---@return fun(dispatchers: vim.lsp.rpc.Dispatchers, config: vim.lsp.ClientConfig): marimo.lsp.Connection
local function proxy(session, inner, reconnect)
  return function(dispatchers, config)
    -- From the server.
    local stopping = false
    local ours = vim.tbl_extend("force", {}, dispatchers)
    ours.notification = function(method, params)
      local cell = method == "textDocument/publishDiagnostics" and type(params) == "table" and session.cells[params.uri]
      if cell then
        record_diagnostics(session, params.uri, cell, params.diagnostics or {})
        -- Neovim's handler would create a buffer for an unopened cell.
        if not cell.buffer or not cell.diagnostics_enabled then return end
      end
      return dispatchers.notification(method, params)
    end
    ours.on_exit = function(...)
      local retry = not stopping and not session.closed and (not session.retry_after or vim.uv.now() >= session.retry_after)
      session.closed = true
      if M.sessions[session.key] == session then M.sessions[session.key] = nil end
      for uri, cell in pairs(session.cells) do
        if cell.diagnostics and #cell.diagnostics > 0 then record_diagnostics(session, uri, cell, {}) end
      end
      dispatchers.on_exit(...)
      -- Let Neovim detach the old client first. Closing a notebook in the
      -- meantime removes its entry, so only notebooks still open rejoin.
      vim.schedule(function()
        for _, entry in ipairs(vim.list_slice(session.entries)) do
          if retry and vim.lsp.is_enabled(session.name) then reconnect(entry) end
          release(session, entry)
        end
      end)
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
        elseif method == "shutdown" then
          stopping = true
        end
        return rpc.request(method, params, callback, notify_reply)
      end,
      notify = function(method, params)
        local uri = type(params) == "table" and type(params.textDocument) == "table" and params.textDocument.uri
        local cell = uri and session.cells[uri]
        if uri and cell and cell.buf and method:find("^textDocument/") then
          -- A cell's buffer: it reaches the server as part of the notebook, never as a file.
          local handle = from_buffer[method]
          if handle and not session.closed then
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
      terminate = function()
        stopping = true
        return rpc.terminate()
      end,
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

---@param session marimo.lsp.Session
---@param entry marimo.lsp.Entry
---@param buf integer
---@param enabled boolean
local function attach(session, entry, buf, enabled)
  local uri = uri_of_buf(buf)
  local cell = session.cells[uri] or { entry = entry }
  session.cells[uri], cell.buf = cell, buf
  cell.diagnostics_enabled = enabled
  if not session.closed then vim.lsp.buf_attach_client(buf, session.client_id) end
end

--- Join the session for this server, starting it if this is its first notebook.
---@param book marimo.lsp.Book
---@param config vim.lsp.Config
---@param retry_after? number
---@return marimo.lsp.Session?
local function connect(book, config, retry_after)
  local notebook, opts = book.notebook, book.opts
  local name = config.name
  if not name or not config.cmd then return end
  local server = opts.server and opts.server(name) or {}
  local address = server.address or notebook.uri
  if M.refused[kind(name, notebook, address)] then return end

  local root = root_of(config, opts)
  local key = table.concat({ name, root or "", server.settings and vim.inspect(server.settings) or "" }, "\n")
  local session = M.sessions[key] or { name = name, key = key, ready = false, closed = false, entries = {}, cells = {} }
  -- An in-process server can initialize inside vim.lsp.start. Register the
  -- notebook before the server answers the capability check.
  local entry = { book = book, address = address }
  session.entries[#session.entries + 1] = entry
  book.entries[session] = entry
  if M.sessions[key] then
    if session.ready then admit(session, entry) end
    return book.entries[session] and session
  end

  M.sessions[key] = session
  session.retry_after = retry_after
  local own = vim.deepcopy(config)
  own.name = name .. M.suffix
  own.cmd = proxy(session, config.cmd, function(previous)
    -- If the replacement exits within 30 seconds, leave it stopped.
    local replacement = connect(previous.book, config, vim.uv.now() + 30000)
    if not replacement then return end
    for _, cell in pairs(session.cells) do
      if cell.entry == previous and cell.buf and api.nvim_buf_is_loaded(cell.buf) then
        attach(replacement, previous.book.entries[replacement], cell.buf, cell.diagnostics_enabled ~= false)
      end
    end
  end)
  own.root_dir, own.root_markers, own.workspace_folders = root, nil, nil
  if server.settings then own.settings = vim.tbl_deep_extend("keep", own.settings or {}, server.settings) end
  session.client_id = vim.lsp.start(own, { attach = false, reuse_client = function() return false end })
  if not session.client_id and M.sessions[key] == session then
    M.sessions[key] = nil
    release(session, entry)
  end
  return book.entries[session] and session
end

--- Open a notebook on every server the user has enabled for its filetype,
--- starting the ones not yet running. If a server exits unexpectedly, its
--- open notebooks and cell buffers reconnect to a shared replacement.
--- The `on_diagnostics` callback can run during a notebook update, including
--- for cells that have never had a buffer. Its ranges use the server's position encoding.
---@param notebook marimo.lsp.Notebook
---@param opts marimo.lsp.Options
---@return marimo.lsp.Book
function M.open(notebook, opts)
  local book = setmetatable({ notebook = notebook, opts = opts, entries = {} }, Book)
  for _, config in ipairs(vim.lsp.get_configs({ enabled = true, filetype = opts.filetype })) do
    connect(book, config)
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

--- Attach a cell buffer to this notebook's language servers.
--- For a hidden editor, pass false and call `set_diagnostics_enabled` when the editor becomes visible.
---@param buf integer Buffer whose name matches the cell URI.
---@param diagnostics_enabled? boolean Publish server diagnostics in this buffer on attachment. Defaults to true.
function Book:attach(buf, diagnostics_enabled)
  for session, entry in pairs(self.entries) do
    attach(session, entry, buf, diagnostics_enabled ~= false)
  end
end

--- Set whether Neovim publishes this notebook's LSP diagnostics in a cell buffer.
--- Disabling clears each server's entries from `vim.diagnostic.get(buf)`.
--- The buffer stays attached and `on_diagnostics` continues to receive reports.
--- Enabling restores the latest report from each server.
---@param buf integer Attached cell buffer.
---@param enabled boolean
function Book:set_diagnostics_enabled(buf, enabled)
  local uri = uri_of_buf(buf)
  for session in pairs(self.entries) do
    local cell = session.cells[uri]
    if cell and cell.buf == buf and cell.diagnostics_enabled ~= enabled then
      cell.diagnostics_enabled = enabled
      if cell.buffer and cell.diagnostics and #cell.diagnostics > 0 then
        session.client.notification("textDocument/publishDiagnostics", { uri = uri, diagnostics = enabled and cell.diagnostics or {} })
      end
    end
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
