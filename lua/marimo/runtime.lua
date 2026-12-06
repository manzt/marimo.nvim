-- The loop that runs one attached notebook.
--
--   dispatch(msg) → update(model, msg) → commands → effects → more messages
--   render()      → view(model) → Frame → ui
--
-- Dispatch is synchronous: when it returns, the model reflects the message.
-- Drawing is deferred and coalesced, because a message can arrive where the
-- editor forbids changing buffers (inside `on_lines`), and because host
-- events come in bursts.

local app = require("marimo.app.update")
local Cmd = require("marimo.app.cmd")
local effects = require("marimo.effects")
local sync = require("marimo.app.sync")
local view = require("marimo.app.view")

local M = {}

---@class marimo.Program
---@field model marimo.Model
---@field ui marimo.ui.Notebook Editor handles: buffers, windows, marks.
---@field stream? fun() Stops the event stream.
---@field host_job? integer A host this Neovim started, stopped on detach.
---@field on_stop fun() Called once when the notebook is detached.
---@field on_host_change? fun() Called after host events are applied, on connection loss, and once on detach with `stopped` set.
---@field requests integer How many requests this loop has made; numbers their keys.
---@field report_progress? fun(cmd: marimo.Cmd.Progress) Updates this notebook's kernel startup message.
---@field private queue marimo.Msg[]
---@field private busy boolean
---@field private drawing boolean
---@field stopped boolean The loop has stopped. Set only here.
local Program = {}
Program.__index = Program

M.render_delay_ms = 20

--- Carry out commands.
---@param cmds marimo.Cmd[]
---@param locked? boolean Buffers cannot change now; run them on the next tick.
function Program:run(cmds, locked)
  for _, cmd in ipairs(cmds) do
    if locked then
      vim.schedule(function() effects.run(self, cmd) end)
    else
      effects.run(self, cmd)
    end
  end
end

--- Tell the loop something happened.
---@param msg marimo.Msg
---@param locked? boolean The caller is inside `on_lines`; buffers cannot change now.
function Program:dispatch(msg, locked)
  if self.stopped then return end
  self.queue[#self.queue + 1] = msg
  if self.busy then return end -- a message sent while handling another waits its turn
  self.busy = true
  while #self.queue > 0 and not self.stopped do
    local head = table.remove(self.queue, 1)
    -- A message that fails is reported and dropped. Raised from here, it
    -- would leave `busy` set, and every later message would wait forever.
    local ok, err = xpcall(function()
      self:run(app.update(self.model, head), locked)
      local on_host_change = self.on_host_change
      if on_host_change and (head.type == "received_events" or head.type == "lost_connection" or head.type == "gave_up_reconnecting") then
        if locked then vim.schedule(on_host_change) else on_host_change() end
      end
    end, debug.traceback)
    if not ok then
      vim.schedule(function()
        effects.notify(("failed to handle %s; the view may be out of date\n%s"):format(head.type, err), "error")
      end)
    end
  end
  self.busy = false
  if self.stopped then return end
  -- Cell buffers must match their drafts before the next keystroke, or the
  -- keystroke would report text that lacks a change the host just made.
  if not locked then self.ui:sync_editors(self.model.drafts) end
  self:schedule_render()
end

function Program:schedule_render()
  if self.drawing then return end
  self.drawing = true
  vim.defer_fn(function()
    self.drawing = false
    self:render()
  end, M.render_delay_ms)
end

--- Draw the model now.
function Program:render()
  if self.stopped then return end
  local frame = view.view(self.model)
  if frame then
    self.ui:draw(frame)
  else
    self.ui:report(view.status(self.model))
  end
end

--- Whether an edit or a save is waiting on the host. `:write` waits on this.
---@return boolean
function Program:saving() return sync.busy(self.model) end

--- Whether a change the user made to the notebook's cells has yet to come
--- back from the host. Keys that change cells wait on this, so the next key
--- acts on the notebook as that change left it.
---@return boolean
function Program:restructuring()
  return not self.stopped and (self.model.restructuring > 0 or self.model.jump ~= nil)
end

--- Stop everything. Called when the notebook buffer goes away.
function Program:stop()
  if self.stopped then return end
  self.stopped = true
  if self.on_host_change then self.on_host_change() end
  if self.stream then self.stream() end
  if self.host_job then pcall(vim.fn.jobstop, self.host_job) end
  self.on_stop()
  -- Let progress listeners update their own UI after BufWipeout has finished.
  if self.report_progress then self:run({ Cmd.progress("cancel", "Notebook detached") }, true) end
end

---@class marimo.ProgramOpts
---@field live_edit boolean
---@field language_servers boolean
---@field decisions table<string, string>
---@field host_job? integer
---@field on_stop fun()

---@param book marimo.Book
---@param opts marimo.ProgramOpts
---@return marimo.Program
function M.start(book, opts)
  local model, cmds = app.init(book, {
    live_edit = opts.live_edit,
    language_servers = opts.language_servers,
    owns_host = opts.host_job ~= nil,
    decisions = opts.decisions,
    session = ("nvim-%x-%x"):format(vim.uv.hrtime(), math.random(0, 0xffffff)),
  })
  local program = setmetatable({
    model = model,
    host_job = opts.host_job,
    on_stop = opts.on_stop,
    requests = 0,
    queue = {},
    busy = false,
    drawing = false,
    stopped = false,
  }, Program)
  program.ui = require("marimo.ui.notebook").create(program)
  program:run(cmds)
  return program
end

return M
