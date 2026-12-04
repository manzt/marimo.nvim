-- marimo.nvim: a Neovim client for the marimo host protocol.
--
--   require("marimo").setup({ ... })   optional; see config.lua
--   :Marimo        pick a notebook from the hosts running on this machine, or stop a host
--   :MarimoEdit    attach to the current notebook file, starting a host if needed
--   :MarimoOpen    show the current notebook in the host's own interface

local Msg = require("marimo.app.msg")
local config = require("marimo.config")
local effects = require("marimo.effects")

local M = {}

--- Attached notebooks, by host and notebook id.
---@type table<string, marimo.Program>
local programs = {}

---@param opts? table
function M.setup(opts) config.setup(opts) end

--- Attach to a notebook and show it in the current window.
---@param book marimo.Book
---@param host_job? integer A host this Neovim started for the notebook.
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

--- Show the notebooks on this machine's hosts, to attach to one or stop its host.
function M.pick() require("marimo.ui.picker").open() end

--- Attach to the notebook in the current buffer, starting a host if none
--- serves it.
function M.edit() require("marimo.launch").current(true, M.attach) end

--- For a statusline, as fugitive's `FugitiveStatusline()` is: what the
--- notebook in the current buffer is doing, or nothing in any other buffer.
--- `vim.b.marimo_status` is the same without the brackets.
---@return string
function M.statusline()
  local status = vim.b.marimo_status
  return status and ("[marimo %s]"):format(status) or ""
end

--- Show the notebook in the current buffer in its host's own interface.
function M.open()
  require("marimo.launch").current(false, function(book)
    if not vim.tbl_contains(book.operations, "notebook.open") then return effects.notify("Host has not granted notebook.open") end
    require("marimo.protocol.client").request(book.host, { op = "notebook.open", params = { notebook_id = book.id } }, function(result)
      if not result.ok then effects.notify(result.message or "Could not open the notebook", "error") end
    end)
  end)
end

return M
