local Msg = require("marimo.app.msg")
local config = require("marimo.config")
local effects = require("marimo.effects")

local M = {}

--- Attached notebooks, by host and notebook id.
---@type table<string, marimo.Program>
local programs = {}

---@param opts? table
function M.setup(opts) config.setup(opts) end

--- Show a catalog notebook in the current window. Attaching again to the same
--- notebook on the same host reuses its live buffer.
---@param book marimo.Book
---@param host_job? integer Job ID of a host started for this notebook. Detaching stops that job.
---@return marimo.Program? program Nil when the notebook could not be attached.
function M.attach(book, host_job)
  local lock = require("marimo.ui.source_lock")
  if lock.unsaved(book.file) then
    effects.notify("Save your source changes with :write before attaching the live view")
    return
  end
  local key = book.host.key .. "/" .. book.id
  local program = programs[key]
  if program then
    program.host_job = program.host_job or host_job
    vim.api.nvim_set_current_buf(program.ui.buf)
    program:dispatch(Msg.invoked_attach())
    return program
  end
  local release = lock.hold(book.file)
  program = require("marimo.runtime").start(book, {
    live_edit = config.options.live_edit,
    language_servers = config.options.language_servers ~= false,
    decisions = config.options.decisions,
    host_job = host_job,
    on_stop = function()
      programs[key] = nil
      release()
    end,
  })
  programs[key] = program
  return program
end

--- Browse notebooks advertised by running local hosts, including notebooks with no kernel.
function M.pick() require("marimo.ui.picker").open() end

local notebook_extensions = { py = true, md = true, markdown = true, qmd = true }

--- Edit the current file as a live notebook in Neovim.
--- Write a named Python or Markdown notebook first if it is new or modified.
--- Attach directly when one catalog entry matches the file. If several match,
--- prompt for one. If none match, start a host for the saved file.
function M.edit()
  local api = vim.api
  local buf = api.nvim_get_current_buf()
  if vim.bo[buf].buftype == "" then
    local name = api.nvim_buf_get_name(buf)
    if name == "" then return effects.notify("Name this buffer with :file notebook.py, or choose a notebook with :Marimo") end
    local ext = vim.fn.fnamemodify(name, ":e")
    if notebook_extensions[ext] and (vim.bo[buf].modified or not vim.uv.fs_stat(name)) then
      local win = api.nvim_get_current_win()
      local ok, err = pcall(vim.cmd.write)
      if not ok then return effects.notify(tostring(err), "error") end
      if api.nvim_get_current_win() ~= win or api.nvim_get_current_buf() ~= buf then return end
    end
  end
  require("marimo.launch").current(true, M.attach)
end

--- Return the current notebook's status for display in a statusline.
--- Other buffers return an empty string. `vim.b.marimo_status` holds the unformatted status.
---@return string
function M.statusline()
  local status = vim.b.marimo_status
  return status and ("[marimo %s]"):format(status) or ""
end

--- Ask a running host to open the current file in its own interface.
function M.open()
  require("marimo.launch").current(false, function(book)
    if not vim.tbl_contains(book.operations, "notebook.open") then return effects.notify("Host has not granted notebook.open") end
    require("marimo.protocol.client").request(book.host, { op = "notebook.open", params = { notebook_id = book.id } }, function(result)
      if not result.ok then effects.notify(result.message or "Could not open the notebook", "error") end
    end)
  end)
end

return M
