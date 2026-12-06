-- Run sandbox.py in the kernel without adding a notebook cell. The HTTP
-- reply to runtime.execute identifies the run. Its progress and final result
-- arrive on the notebook event stream, sometimes before the HTTP reply.
local client = require("marimo.protocol.client")
local Model = require("marimo.app.model")
local M = {}

local result_prefix = "marimo.nvim/env "
local sandbox_source

local function scratch_code(payload)
  if not sandbox_source then
    local path = assert(vim.api.nvim_get_runtime_file("lua/marimo/env/sandbox.py", false)[1], "MarimoEnv could not find lua/marimo/env/sandbox.py")
    sandbox_source = table.concat(vim.fn.readfile(path), "\n")
  end
  local function encoded(text) return "b64decode('" .. vim.base64.encode(text) .. "').decode('utf-8')" end
  return table.concat({
    "from base64 import b64decode", "import json as _json", "_env = {}",
    "exec(" .. encoded(sandbox_source) .. ", _env)",
    "_answer = await _env['respond'](" .. encoded(vim.json.encode(payload)) .. ")",
    "print('" .. result_prefix .. "' + _json.dumps(_answer, separators=(',', ':')))",
  }, "\n")
end

--- Console records are keyed by ID and may arrive out of sequence.
---@param records marimo.Records
---@param execution_id string
local function execution_stdout(records, execution_id)
  local entries = {}
  for _, entry in pairs(records.console) do
    if entry.execution_id == execution_id and entry.content.kind == "text" and entry.content.stream == "stdout" then
      entries[#entries + 1] = entry
    end
  end
  table.sort(entries, function(a, b) return a.seq < b.seq end)
  return table.concat(vim.tbl_map(function(entry) return entry.content.text end, entries))
end

---@class marimo.env.Request
---@field operation "read"|"preview"|"write"
---@field previous? string Manifest the draft was based on. Required for preview and write.
---@field manifest? string Edited TOML when the user is working in the manifest view.
---@field lines? string[] Direct requirements when the user is working in the package view.
---@field actions? marimo.env.Actions

---@class marimo.env.Reply
---@field runtime? string ID of the kernel that handled the request.
---@field snapshot? marimo.env.Snapshot Current environment after a read or write.
---@field manifest? string Validated TOML returned by a preview.
---@field actions? marimo.env.Actions
---@field error? string May accompany a snapshot if the manifest was saved before sync failed.
---@field issues? { line: integer, message: string }[] Validation errors by one-based requirement line.

--- Start one request for the panel. Progress goes to panel:progress and the
--- final reply to panel:receive. The panel allows one request at a time.
---@param panel marimo.env.Panel
---@param payload marimo.env.Request
---@param expected_runtime? string Kernel that supplied the draft's base manifest.
function M.request(panel, payload, expected_runtime)
  local program = panel.nb.program
  local model = program.model
  local kernel = Model.kernel(model)
  if not model.ops["runtime.execute"] then return panel:receive({ error = "Host has not granted runtime.execute" }) end
  if model.phase ~= "live" or not kernel or kernel.state.status ~= "ready" then
    return panel:receive({ error = "MarimoEnv needs a running kernel. Use :MarimoStart in the notebook." })
  end
  local runtime_id = kernel.id
  if expected_runtime and runtime_id ~= expected_runtime then
    return panel:receive({ error = "The kernel changed. Use R to reload its environment." })
  end
  local ok, code = pcall(scratch_code, payload)
  if not ok then return panel:receive({ error = tostring(code) }) end

  local run_id
  local waiting_for_output, last_step = false, 0
  local function finish(answer)
    panel.check_request = nil
    answer.runtime = runtime_id
    panel:receive(answer)
  end

  local function report_progress(text)
    for line in text:gmatch("marimo%.nvim/env%-progress ([^\n]+)\n") do
      local ok, report = pcall(vim.json.decode, line)
      if ok and type(report) == "table" then
        local step, message = report[1], report[2]
        if type(step) == "number" and type(message) == "string" and step > last_step then
          last_step = step
          panel:progress(message)
        end
      end
    end
  end

  -- Each request owns its callback. A late reply or timer can then tell
  -- whether the panel has already started another request.
  local function check_request()
    if panel.check_request ~= check_request or program.stopped then return end
    local current = Model.kernel(model)
    if model.phase ~= "live" or not current or current.id ~= runtime_id or current.state.status ~= "ready" then
      return finish({ error = "Lost contact with the runtime. Use R to check the host before retrying." })
    end
    if not run_id then return end
    for id, execution in pairs(model.records.execution) do
      if execution.run_id == run_id and execution.runtime_id == runtime_id and not execution.cell_id then
        local text = execution_stdout(model.records, id)
        report_progress(text)
        local line = text:match(vim.pesc(result_prefix) .. "([^\n]+)")
        if line then
          local decoded, answer = pcall(vim.json.decode, line)
          if decoded and type(answer) == "table" then return finish(answer) end
        end
        local outcome = execution.state.outcome
        if outcome and outcome.kind == "failed" then return finish({ error = outcome.error.message }) end
      end
    end
    local run = model.records.run[run_id]
    if run and run.state.status == "completed" then
      if run.state.outcome.kind ~= "succeeded" then return finish({ error = "Environment request " .. run.state.outcome.kind }) end
      -- A successful run can finish before its last stdout record arrives.
      if not waiting_for_output then
        waiting_for_output = true
        vim.defer_fn(function()
          if panel.check_request == check_request and not program.stopped then
            finish({ error = "The run ended without an environment result. Use R to reload." })
          end
        end, 3000)
      end
    end
  end

  panel.check_request = check_request
  if payload.operation == "write" then panel:progress("Syncing…") end
  client.request(model.book.host, { op = "runtime.execute", params = { notebook_id = model.book.id }, body = { code = code } }, function(result)
    if panel.check_request ~= check_request or program.stopped then return end
    if not result.ok then return finish({ error = result.message or "Environment request failed" }) end
    run_id = result.data.id
    check_request()
  end)
end

return M
