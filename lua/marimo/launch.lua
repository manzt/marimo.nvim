-- Resolve a local file to a notebook in a running host's catalog. A launch
-- command may wrap the server, so discovery matches the published file path.

local api = vim.api
local config = require("marimo.config")
local discovery = require("marimo.discovery")
local effects = require("marimo.effects")
local lock = require("marimo.ui.source_lock")

local M = {}

M.poll_ms = 500

--- Files with a search in progress, so a second request does not start a
--- second host.
---@type table<string, true>
local searching = {}
local notebook_extensions = { py = true, md = true, markdown = true, qmd = true }

--- Start a host for a file. Its last stderr line explains a failed start.
---@param file string
---@param exited fun(code: integer, detail: string)
---@return integer job
local function start_host(file, exited)
  local detail = ""
  return vim.fn.jobstart(config.host_command(file), {
    cwd = vim.fs.dirname(file),
    on_stderr = function(_, lines)
      for _, line in ipairs(lines) do
        -- The host prints its URL with an access token; keep that out of messages.
        if line ~= "" then detail = line:gsub("https?://%S+", "[URL]"):sub(1, 400) end
      end
    end,
    on_exit = function(_, code) exited(code, detail) end,
  })
end

--- Find catalog entries for the current file and prompt if several match.
--- On selection, call `on_notebook` with the entry and any host job started
--- for it. Returning the attached program keeps the job running and forwards
--- its exit to the program. Canceling the selection skips the callback.
---@param start_if_missing boolean Launch a host for the saved file if discovery finds no match.
---@param on_notebook fun(notebook: marimo.Book, host_job: integer?): marimo.Program?
function M.current(start_if_missing, on_notebook)
  local win, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  if start_if_missing and vim.bo[buf].buftype == "" and notebook_extensions[vim.fn.expand("%:e")] then
    local ok, err = pcall(vim.cmd.update)
    if not ok then return effects.notify(tostring(err), "error") end
    if api.nvim_get_current_win() ~= win or api.nvim_get_current_buf() ~= buf then return end
  end
  local file = lock.path(buf)
  if not file then return effects.notify("Open a notebook file, name this buffer with :file notebook.py, or choose one with :Marimo") end
  if start_if_missing and lock.unsaved(file) then return effects.notify("Save your source changes with :write before :MarimoEdit") end
  if searching[file] then return effects.notify("Already connecting to " .. vim.fs.basename(file)) end
  searching[file] = true

  local job, started_at ---@type integer?, integer?
  local release = start_if_missing and lock.hold(file) or function() end
  local done = false
  local function finish(reason, keep_job)
    if done then return end
    done = true
    searching[file] = nil
    if job and not keep_job then pcall(vim.fn.jobstop, job) end
    release()
    if reason then effects.notify(reason) end
  end
  --- The user moved on; stop quietly.
  local function abandoned()
    if done then return true end
    if api.nvim_get_current_win() == win and api.nvim_get_current_buf() == buf and lock.path(buf) == file then return false end
    finish()
    return true
  end
  local function take(book)
    if abandoned() then return end
    if not book then return finish() end
    local ok, result = pcall(on_notebook, book, job)
    local taken = ok and result ~= nil
    finish(not ok and tostring(result) or nil, taken)
    if taken and job and type(result) == "table" and result.dispatch then
      -- From here the notebook's loop hears about the host's exit.
      M.watch(job, result)
    end
  end

  local function search()
    if abandoned() then return end
    discovery.notebooks(function(books, errors)
      if abandoned() then return end
      local matches = vim.tbl_filter(function(book)
        return book.file ~= nil and (vim.uv.fs_realpath(book.file) or vim.fs.normalize(book.file)) == file
      end, books)
      if #matches == 1 then return take(matches[1]) end
      if #matches > 1 then
        return vim.ui.select(matches, {
          prompt = "Choose host",
          format_item = function(book) return ("%s · %s · %s"):format(book.project, book.runtime, book.host.name) end,
        }, take)
      end
      if not start_if_missing then return finish(errors[1] or "No host serves this file. Use :MarimoEdit to start one.") end
      if not job then
        if vim.fn.filereadable(file) ~= 1 then return finish("Save the notebook to disk before :MarimoEdit") end
        local cmd = config.host_command(file)
        if vim.fn.executable(cmd[1]) ~= 1 then return finish(cmd[1] .. " is not installed; set host.cmd in setup()") end
        effects.notify("Starting a host for " .. vim.fs.basename(file) .. "…")
        started_at = vim.uv.now()
        local started ---@type integer
        started = start_host(file, function(code, detail)
          M.exited[started] = { code = code, detail = detail }
          if not done then
            job = nil
            finish(("Host exited (%d)%s"):format(code, detail ~= "" and " — " .. detail or ""))
          end
        end)
        if started <= 0 then return finish("Could not start " .. cmd[1]) end
        job = started
      elseif vim.uv.now() - started_at > config.options.host.startup_timeout_ms then
        return finish("Timed out waiting for the host to list " .. vim.fs.basename(file))
      end
      vim.defer_fn(search, M.poll_ms)
    end)
  end
  search()
end

--- Exit details of hosts this Neovim started, by job id.
---@type table<integer, { code: integer, detail: string }>
M.exited = {}

--- Tell a notebook's loop when the host started for it exits.
---@param job integer
---@param program marimo.Program
function M.watch(job, program)
  local Msg = require("marimo.app.msg")
  local timer = assert(vim.uv.new_timer())
  timer:start(1000, 1000, vim.schedule_wrap(function()
    local exit = M.exited[job]
    if not exit and vim.fn.jobwait({ job }, 0)[1] == -1 then return end
    timer:close()
    M.exited[job] = nil
    program:dispatch(Msg.lost_host(exit and exit.code or -1, exit and exit.detail or ""))
  end))
end

return M
