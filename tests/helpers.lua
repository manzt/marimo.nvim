local M = {}

--- Fail unless two values are deeply equal.
function M.eq(expected, actual, label)
  if not vim.deep_equal(expected, actual) then
    error(("%s\nexpected: %s\n  actual: %s"):format(label or "values differ", vim.inspect(expected), vim.inspect(actual)), 2)
  end
end

---@param id string
---@param code string
---@param version integer
function M.cell(id, code, version)
  return {
    id = id,
    notebook_id = "n1",
    code = code,
    name = "_",
    config = { disabled = false, hide_code = false },
    etag = id .. "-" .. version,
    code_fingerprint = "fp:" .. code,
    version = version,
  }
end

---@param order string[]
---@param version integer
---@param saved? boolean
function M.document(order, version, saved)
  local etag = "d" .. version
  return { notebook_id = "n1", order = order, etag = etag, saved_etag = saved == false and "d0" or etag, order_etag = "o" .. version, version = version }
end

function M.event(name, record) return { name = name, data = record and { [name] = record } or {} } end

M.book = {
  host = { key = "host.json", name = "marimo", url = "http://127.0.0.1:1/api", token = "t" },
  id = "n1",
  name = "demo",
  path = "demo.py",
  project = "tests",
  runtime = "offline",
  operations = { "notebook.edit", "notebook.save", "notebook.open", "runtime.run", "runtime.start", "runtime.restart", "runtime.stop", "runtime.interrupt", "runtime.cancel", "input.reply" },
}

--- A live model holding two cells, `a` then `b`.
---@return marimo.Model
function M.live()
  local app = require("marimo.app.update")
  local Msg = require("marimo.app.msg")
  local model = app.init(M.book, { live_edit = true, language_servers = true, owns_host = false, decisions = {}, session = "me" })
  app.update(model, Msg.received_events({
    M.event("cell", M.cell("a", "x = 1", 1)),
    M.event("cell", M.cell("b", "y = x + 1\ny", 1)),
    M.event("document", M.document({ "a", "b" }, 1)),
    M.event("ready"),
  }))
  return model
end

--- The first bytes of a PNG of the given size, as base64. Enough to size it.
function M.png(width, height)
  local function be32(n) return string.char(0, 0, math.floor(n / 256), n % 256) end
  return vim.base64.encode("\137PNG\r\n\26\n\0\0\0\13IHDR" .. be32(width) .. be32(height))
end

--- Events that give a cell a finished execution showing `media`.
function M.result(cell, code, media)
  local execution = {
    id = "e-" .. cell,
    cell_id = cell,
    runtime_id = "r1",
    code_fingerprint = "fp:" .. code,
    created_at = "1",
    state = { status = "completed", outcome = { kind = "succeeded" }, depends_on = {} },
  }
  return {
    M.event("runtime", { id = "r1", state = { status = "ready" } }),
    M.event("execution", execution),
    M.event("output", { id = "o-" .. cell, execution_id = execution.id, media = media }),
  }
end

--- A host in miniature for a running loop: it keeps cells and their order,
--- applies edits, and a tick later publishes and answers as a host would.
---@param program marimo.Program
---@param client table The protocol client, whose `request` this replaces.
---@param order string[]
function M.host(program, client, order)
  local Msg = require("marimo.app.msg")
  local host = { order = vim.deepcopy(order), version = 1, requests = {} }
  client.request = function(_, request, reply)
    host.requests[#host.requests + 1] = request
    vim.schedule(function()
      host.version = host.version + 1
      local key = request.headers and request.headers["Idempotency-Key"]
      local events, touched = {}, {}
      for _, change in ipairs(request.body and request.body.changes or {}) do
        if change.kind == "create_cell" or change.kind == "replace_cell" then
          local cell = M.cell(change.cell.id, change.cell.code, host.version)
          cell.name = change.cell.name or "_"
          cell.config = change.cell.config or cell.config
          if change.kind == "create_cell" then host.order[#host.order + 1] = cell.id end
          touched[cell.id] = { etag = cell.etag, version = cell.version, code_fingerprint = cell.code_fingerprint }
          events[#events + 1] = { name = "cell", data = { cell = cell, request_id = key } }
        elseif change.kind == "delete_cell" then
          host.order = vim.tbl_filter(function(id) return id ~= change.id end, host.order)
          touched[change.id] = false
          events[#events + 1] = { name = "cell.removed", data = { id = change.id, request_id = key } }
        elseif change.kind == "set_order" then
          host.order = vim.deepcopy(change.order)
        end
      end
      local document = M.document(vim.deepcopy(host.order), host.version, request.op ~= "notebook.save")
      events[#events + 1] = { name = "document", data = { document = document, request_id = key } }
      program:dispatch(Msg.received_events(events))
      reply({ ok = true, status = 200, data = { document = document, cells = touched } })
    end)
  end
  return host
end

--- The commands of one type among `cmds`.
function M.of(cmds, type)
  return vim.tbl_filter(function(cmd) return cmd.type == type end, cmds)
end

return M
