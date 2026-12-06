-- One environment request per notebook. HTTP acceptance and streamed console
-- output can arrive in either order. Only the accepted scratch run can answer.
local Cmd = require("marimo.app.cmd")
local Model = require("marimo.app.model")

local M = {}
M.marker = "marimo.nvim/env "

local function finish(model, value)
  model.env_request = nil
  return { Cmd.env_result(value) }
end

function M.request(model, msg)
  if model.env_request then return { Cmd.notify("An environment request is already in progress") } end
  local kernel = Model.kernel(model)
  if not model.ops["runtime.execute"] then return finish(model, { error = "Host has not granted runtime.execute" }) end
  if model.phase ~= "live" or not kernel or kernel.state.status ~= "ready" then
    return finish(model, { error = "MarimoEnv needs a running kernel. Run a cell first." })
  end
  if msg.runtime and kernel.id ~= msg.runtime then
    return finish(model, { error = "The kernel changed. Use R to reload its environment." })
  end
  model.env_serial = (model.env_serial or 0) + 1
  local writing = msg.payload.operation == "write"
  model.env_request = { serial = model.env_serial, runtime = kernel.id, writing = writing }
  local cmds = { Cmd.env_execute(model.env_serial, msg.payload) }
  if writing then table.insert(cmds, 1, Cmd.env_progress("Syncing…")) end
  return cmds
end

function M.poll(model)
  local pending = model.env_request
  if not pending then return {} end
  local kernel = Model.kernel(model)
  if model.phase ~= "live" or not kernel or kernel.id ~= pending.runtime or kernel.state.status ~= "ready" then
    return finish(model, { error = "Lost contact with the runtime. Use R to check the host before retrying." })
  end
  if not pending.run then return {} end
  local cmds = {}
  for id, execution in pairs(model.records.execution) do
    if execution.run_id == pending.run and execution.runtime_id == pending.runtime and not execution.cell_id then
      local output = {}
      for _, entry in pairs(model.records.console) do
        if entry.execution_id == id and entry.content.kind == "text" and entry.content.stream == "stdout" then
          output[#output + 1] = entry
        end
      end
      table.sort(output, function(a, b) return a.seq < b.seq end)
      local parts = {}
      for i, entry in ipairs(output) do parts[i] = entry.content.text end
      local text = table.concat(parts)
      if pending.writing then
        for frame in text:gmatch("marimo%.nvim/env%-progress ([^\n]+)\n") do
          local ok, report = pcall(vim.json.decode, frame)
          if ok and type(report) == "table" and type(report[1]) == "number" and type(report[2]) == "string" and report[1] > (pending.step or 0) then
            pending.step = report[1]
            cmds[#cmds + 1] = Cmd.env_progress(report[2])
          end
        end
      end
      local line = text:match(vim.pesc(M.marker) .. "([^\n]+)")
      if line then
        local ok, answer = pcall(vim.json.decode, line)
        if ok and type(answer) == "table" then
          answer.runtime = pending.runtime
          return vim.list_extend(cmds, finish(model, answer))
        end
      end
      local outcome = execution.state.outcome
      if outcome and outcome.kind == "failed" then return finish(model, { error = outcome.error.message }) end
    end
  end
  local run = model.records.run[pending.run]
  if run and run.state.status == "completed" then
    if run.state.outcome.kind ~= "succeeded" then return finish(model, { error = "Environment request " .. run.state.outcome.kind }) end
    if not pending.settling then
      pending.settling = true
      cmds[#cmds + 1] = Cmd.env_wait(pending.serial)
    end
  end
  return cmds
end

function M.accept(model, msg)
  local pending = model.env_request
  if not pending or pending.serial ~= msg.serial then return {} end
  if not msg.result.ok then return finish(model, { error = msg.result.message or "Environment request failed" }) end
  pending.run = msg.result.data.id
  return M.poll(model)
end

function M.expired(model, msg)
  if model.env_request and model.env_request.serial == msg.serial then
    return finish(model, { error = "The run ended without an environment result. Use R to reload." })
  end
  return {}
end

return M
