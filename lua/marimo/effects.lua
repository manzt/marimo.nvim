-- Carry out commands and run subscriptions.
--
-- This is where the loop meets the outside: the host, timers, and the parts
-- of the editor that are not the notebook view. Anything with an answer
-- sends it back as a message.

local Msg = require("marimo.app.msg")
local client = require("marimo.protocol.client")

local M = {}

--- The record kinds a notebook view follows.
local kinds = { "notebook", "document", "cell", "runtime", "run", "execution", "output", "console", "variable", "input", "analysis" }

local levels = { info = vim.log.levels.INFO, warn = vim.log.levels.WARN, error = vim.log.levels.ERROR }

---@param text string
---@param level? "info"|"warn"|"error"
function M.notify(text, level) vim.notify("marimo: " .. text, levels[level or "info"]) end

--- Show text in a centred scratch window that `q` or `<Esc>` closes.
---@param title string
---@param text string
function M.show(title, text)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
  vim.bo[buf].modifiable = false
  local width, height = math.min(88, vim.o.columns - 4), math.min(24, vim.o.lines - 5)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    border = "rounded",
    style = "minimal",
    title = " " .. title .. " ",
    width = math.max(1, width),
    height = math.max(1, height),
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
  })
  vim.wo[win].wrap = true
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, function() vim.api.nvim_win_close(win, true) end, { buffer = buf, nowait = true })
  end
end

---@type table<string, fun(program: marimo.Program, cmd: table)>
local run = {}

M.retry_ms = 1000
M.max_retries = 5

--- Follow the notebook's event stream, reopening it when it drops.
---
--- The stream keeps its own place: it remembers the last event id and asks
--- the host to resume from there. If it has no place to resume from, it
--- tells the loop to discard what it holds before the new snapshot arrives.
function run.connect(program)
  if program.stream then program.stream() end
  local book = program.model.book
  local stopped, cursor, failures, opens = false, nil, 0, 0
  local connection ---@type marimo.Connection?
  local open
  local function closed(err)
    if stopped then return end
    failures = failures + 1
    if failures > M.max_retries then return program:dispatch(Msg.gave_up_reconnecting(err or "Host disconnected")) end
    program:dispatch(Msg.lost_connection())
    vim.defer_fn(function()
      if not stopped then open() end
    end, M.retry_ms)
  end
  open = function()
    opens = opens + 1
    local discard = opens > 1 and cursor == nil
    connection = client.stream(
      book.host,
      { op = "notebook.events", params = { notebook_id = book.id }, kinds = kinds, cursor = cursor },
      function(events)
        if stopped then return end
        if discard then
          table.insert(events, 1, { name = "reset", data = {} })
          discard = false
        end
        for _, event in ipairs(events) do
          cursor = event.id or cursor
          if event.name == "ready" then failures = 0 end
        end
        program:dispatch(Msg.received_events(events))
      end,
      closed
    )
  end
  open()
  program.stream = function()
    stopped = true
    if connection then connection.close() end
  end
end

function run.disconnect(program)
  if program.stream then program.stream() end
  program.stream = nil
end

function run.request(program, cmd)
  local book = program.model.book
  -- The host puts this key on the events the request causes, which is how
  -- the loop tells its own changes from another client's.
  program.requests = program.requests + 1
  local key = ("%s-%d"):format(program.model.session, program.requests)
  client.request(book.host, {
    op = cmd.op,
    params = vim.tbl_extend("force", { notebook_id = book.id }, cmd.params or {}),
    body = cmd.body,
    headers = vim.tbl_extend("keep", cmd.headers or {}, { ["Idempotency-Key"] = key }),
    timeout_ms = cmd.timeout_ms,
  }, function(result) program:dispatch(cmd.reply(result)) end)
end

function run.notify(_, cmd) M.notify(cmd.text, cmd.level) end

--- Choose the display once per startup so every update reaches the same message.
---@param title string
---@return fun(cmd: marimo.Cmd.Progress)
local function progress_reporter(title)
  local ok, fidget = pcall(require, "fidget.progress.handle")
  if ok then
    local handle
    return function(cmd)
      if handle then
        handle:report({ message = cmd.text, done = cmd.status ~= "running" })
      else
        handle = fidget.create({ title = title, message = cmd.text, lsp_client = { name = "marimo" } })
      end
    end
  end
  local opts = { kind = "progress", source = "marimo", title = title }
  return function(cmd)
    opts.status = cmd.status
    local id = vim.api.nvim_echo({ { cmd.text } }, false, opts)
    if id ~= -1 then opts.id = id end
  end
end

---@param program marimo.Program
---@param cmd marimo.Cmd.Progress
function run.progress(program, cmd)
  if program.stopped and cmd.status == "running" then return end
  if not program.report_progress then
    if cmd.status ~= "running" then return end
    program.report_progress = progress_reporter(program.model.book.path)
  end
  program.report_progress(cmd)
  if cmd.status ~= "running" then program.report_progress = nil end
end

function run.show(_, cmd) M.show(cmd.title, cmd.text) end

function run.list(program, cmd) program.ui:list(cmd.title, cmd.items) end

function run.choose(program, cmd)
  vim.ui.select(cmd.options, {
    prompt = cmd.prompt,
    format_item = function(option) return option.label end,
  }, function(option)
    program:dispatch(option and Msg.chose_option(cmd.decision, option.id) or Msg.dismissed_decision(cmd.decision))
  end)
end

function run.select(program, cmd)
  program:render() -- the cell may have just arrived
  program.ui:focus(cmd.id, cmd.from)
end

function run.detach(program) program.ui:close() end

function run.locate(program, cmd)
  -- One system call, made here and now. Asked for through libuv's thread
  -- pool it would wait behind whatever else is there, a slow name lookup
  -- included.
  local found = vim.uv.fs_stat(cmd.path) ~= nil
  vim.schedule(function() program:dispatch(cmd.reply(vim.uv.os_gethostname(), found)) end)
end

---@param program marimo.Program
---@param cmd marimo.Cmd
function M.run(program, cmd) run[cmd.type](program, cmd) end

return M
