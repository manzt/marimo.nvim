-- The Python file and the live notebook can have independent LSP clients.
local api = vim.api
local locations = require("marimo.lib.source_locations")
local M = {}

-- DiagnosticChanged omits the namespace of an empty report. Observe the writes
-- while filtering so one server can clear its findings without clearing another's.
local files = {}
local set, uninstall

local function server_name(ns)
  local name = vim.diagnostic.get_namespace(ns).name
  return name:match("^nvim%.lsp%.(.-)%.%d+$") or name:match("^nvim%.lsp%.(.-)%.%d+%.")
end

-- Remember only reports with entries owned by a notebook. When reconciling
-- an existing report, compare the omitted indices to avoid publishing it again.
local function project(state, ns, buf, report, opts, incoming)
  local server = server_name(ns)
  local keep, omitted = {}, {}
  for i, d in ipairs(report) do
    local shared = false
    for _, index in pairs(state.notebooks) do
      if locations.contains(index, server, d) then
        shared = true
        break
      end
    end
    if shared then omitted[#omitted + 1] = i else keep[#keep + 1] = d end
  end
  local old = state.hidden[ns]
  state.hidden[ns] = #omitted > 0 and { report = report, opts = opts, omitted = omitted } or nil
  if incoming or not vim.deep_equal(omitted, old and old.omitted or {}) then
    set(ns, buf, #omitted > 0 and keep or report, opts)
  end
end

local function install()
  local previous_set, previous_reset = vim.diagnostic.set, vim.diagnostic.reset
  local active = files
  local function publish(ns, buf, report, opts)
    local state = active[buf == 0 and api.nvim_get_current_buf() or buf]
    if state and server_name(ns) then return project(state, ns, buf, report, opts, true) end
    return previous_set(ns, buf, report, opts)
  end
  local function clear(ns, buf)
    for b, state in pairs(active) do
      if not buf or b == (buf == 0 and api.nvim_get_current_buf() or buf) then
        if ns then state.hidden[ns] = nil else state.hidden = {} end
      end
    end
    return previous_reset(ns, buf)
  end
  set = previous_set
  vim.diagnostic.set, vim.diagnostic.reset = publish, clear
  return function()
    if vim.diagnostic.set == publish then vim.diagnostic.set = previous_set end
    if vim.diagnostic.reset == clear then vim.diagnostic.reset = previous_reset end
    files = {}
  end
end

local function refresh(buf, state)
  local reports = {}
  for _, d in ipairs(vim.diagnostic.get(buf)) do
    if not state.hidden[d.namespace] and server_name(d.namespace) then
      reports[d.namespace] = reports[d.namespace] or {}
      table.insert(reports[d.namespace], d)
    end
  end
  for ns, saved in pairs(state.hidden) do reports[ns] = saved.report end
  for ns, report in pairs(reports) do
    local saved = state.hidden[ns]
    project(state, ns, buf, report, saved and saved.opts, false)
  end
end

--- Release the file's diagnostics when the notebook closes or its source buffer changes.
---@param nb marimo.ui.Notebook
function M.close(nb)
  local source = nb.source_diagnostics
  if not source then return end
  nb.source_diagnostics = nil
  local buf = source.buf
  local state = files[buf]
  if not state then return end
  state.notebooks[nb.buf] = nil
  if api.nvim_buf_is_valid(buf) then refresh(buf, state) end
  if not next(state.notebooks) then files[buf] = nil end
  if not next(files) then uninstall() end
end

--- Prefer the live notebook for findings that also appear in its Python file.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
function M.draw(nb, frame)
  local file = nb.program.model.book.file
  if not file then return end
  local buf = vim.fn.bufnr(file)
  if nb.source_diagnostics and nb.source_diagnostics.buf ~= buf then M.close(nb) end
  if buf < 0 or not api.nvim_buf_is_loaded(buf) then return M.close(nb) end
  local source = nb.source_diagnostics
  local cells = {}
  for _, span in ipairs(frame.spans) do
    for server, found in pairs(frame.cells[span.id].served) do
      if #found > 0 then
        cells[span.id] = cells[span.id] or { lines = span.lines, served = {} }
        cells[span.id].served[server] = found
      end
    end
  end
  if not next(cells) then return M.close(nb) end
  local tick = api.nvim_buf_get_changedtick(buf)
  if source and source.tick == tick and vim.deep_equal(source.cells, cells) then return end
  local index = locations.index(api.nvim_buf_get_lines(buf, 0, -1, false), cells)
  if not next(index) then return M.close(nb) end
  if not next(files) then uninstall = install() end
  local state = files[buf] or { notebooks = {}, hidden = {} }
  nb.source_diagnostics = { buf = buf, tick = tick, cells = cells }
  files[buf], state.notebooks[nb.buf] = state, index
  refresh(buf, state)
end

return M
