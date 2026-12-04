-- What to say to a language server about a notebook, as data.
--
-- Nothing here sends anything. Each function takes what a server holds and
-- what it should hold, and gives the parameters of the LSP notification
-- that takes it from one to the other.

local M = {}

-- Neovim 0.13 names this `vim.uri.to_fname` and marks the older name
-- deprecated; 0.12 has only the older one.
---@diagnostic disable-next-line: deprecated
local fname_of = vim.uri and vim.uri.to_fname or vim.uri_to_fname

---@class marimo.lsp.Held A cell's document as a server holds it.
---@field uri string
---@field language string
---@field text string
---@field version integer

--- Which cells of a notebook a server asked for, or nil when it did not
--- ask for the notebook.
---@param sync table The server's `notebookDocumentSync`.
---@param kind string The notebook's type.
---@param uri string The URI the server is given for the notebook.
---@return (fun(cell: { language: string }): boolean)?
function M.takes(sync, kind, uri)
  local every, languages, any = false, {}, false
  for _, item in ipairs(sync.notebookSelector or {}) do
    local filter = item.notebook
    local ok = filter == nil or filter == kind
    if type(filter) == "table" then
      ok = (filter.notebookType == nil or filter.notebookType == kind)
        and (filter.scheme == nil or filter.scheme == uri:match("^(%a[%w+.-]*):"))
        and (filter.pattern == nil or vim.glob.to_lpeg(filter.pattern):match(fname_of(uri)) ~= nil)
    end
    if ok then
      any = true
      if not item.cells then every = true end
      for _, cell in ipairs(item.cells or {}) do
        languages[cell.language] = true
      end
    end
  end
  if not any then return nil end
  return function(cell) return every or languages[cell.language] == true end
end

---@param cells marimo.lsp.Held[]
---@return table<string, marimo.lsp.Held>
local function by_uri(cells)
  local out = {}
  for _, cell in ipairs(cells) do
    out[cell.uri] = cell
  end
  return out
end

--- Give each cell the version the server will know its text by. A cell
--- that comes with a version keeps it: that is a buffer's, and Neovim
--- checks an edit a server sends against it. Any other cell counts its own
--- changes from one.
---@param old marimo.lsp.Held[] What the server holds.
---@param want { uri: string, language: string, text: string, version?: integer }[]
---@return marimo.lsp.Held[]
function M.versioned(old, want)
  local was, out = by_uri(old), {}
  for _, cell in ipairs(want) do
    local before = was[cell.uri]
    local version = cell.version
    if not version then version = not before and 1 or before.text == cell.text and before.version or before.version + 1 end
    out[#out + 1] = { uri = cell.uri, language = cell.language, text = cell.text, version = version }
  end
  return out
end

---@param cell marimo.lsp.Held
local function text_document(cell) return { uri = cell.uri, languageId = cell.language, version = cell.version, text = cell.text } end

---@param cell marimo.lsp.Held
local function code(cell) return { kind = 2, document = cell.uri } end

--- `notebookDocument/didOpen`.
---@param uri string The notebook's, to this server.
---@param kind string The notebook's type.
---@param cells marimo.lsp.Held[]
---@return table
function M.open(uri, kind, cells)
  return {
    notebookDocument = { uri = uri, notebookType = kind, version = 1, cells = vim.tbl_map(code, cells) },
    cellTextDocuments = vim.tbl_map(text_document, cells),
  }
end

--- `notebookDocument/didChange`, or nil when nothing differs.
---
--- The order changes by one splice: what the two lists share at each end
--- stays, and the middle is replaced. A cell whose text or version differs
--- is sent whole.
---@param uri string The notebook's, to this server.
---@param version integer The notebook's version after the change.
---@param old marimo.lsp.Held[]
---@param new marimo.lsp.Held[]
---@return table?
function M.change(uri, version, old, new)
  local was, now = by_uri(old), by_uri(new)
  local changed = {}
  for _, cell in ipairs(new) do
    local before = was[cell.uri]
    if before and (before.text ~= cell.text or before.version ~= cell.version) then
      changed[#changed + 1] = { document = { uri = cell.uri, version = cell.version }, changes = { { text = cell.text } } }
    end
  end

  local head = 0
  while head < #old and head < #new and old[head + 1].uri == new[head + 1].uri do
    head = head + 1
  end
  local tail = 0
  while tail < #old - head and tail < #new - head and old[#old - tail].uri == new[#new - tail].uri do
    tail = tail + 1
  end
  local structure
  if head + tail < #old or head + tail < #new then
    local cells, opened, closed = {}, {}, {}
    for index = head + 1, #new - tail do
      cells[#cells + 1] = code(new[index])
      if not was[new[index].uri] then opened[#opened + 1] = text_document(new[index]) end
    end
    for index = head + 1, #old - tail do
      if not now[old[index].uri] then closed[#closed + 1] = { uri = old[index].uri } end
    end
    structure = {
      array = { start = head, deleteCount = #old - tail - head, cells = #cells > 0 and cells or nil },
      didOpen = #opened > 0 and opened or nil,
      didClose = #closed > 0 and closed or nil,
    }
  end
  if not structure and #changed == 0 then return nil end
  return {
    notebookDocument = { uri = uri, version = version },
    change = { cells = { structure = structure, textContent = #changed > 0 and changed or nil } },
  }
end

--- `notebookDocument/didClose`.
---@param uri string The notebook's, to this server.
---@param cells marimo.lsp.Held[]
---@return table
function M.close(uri, cells)
  return {
    notebookDocument = { uri = uri },
    cellTextDocuments = vim.tbl_map(function(cell) return { uri = cell.uri } end, cells),
  }
end

return M
