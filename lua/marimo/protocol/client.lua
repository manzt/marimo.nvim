-- HTTP requests and event streams to a marimo host, over plain TCP.
--
-- Version 1 of the host protocol is HTTP on a loopback address, so this needs
-- no TLS and no external program. Each call opens its own connection.
--
-- The two parsers at the top are pure: bytes in, callbacks out. Everything
-- below them touches the network. Callbacks given to `request` and `stream`
-- always run on the main loop.

local uv = vim.uv
local routes = require("marimo.protocol.routes")
local uri = require("marimo.lib.uri")

local M = {}

---@class marimo.Host
---@field key string The record's file name; identifies the host.
---@field name string
---@field url string
---@field token string
---@field process? { pid: integer, started_at: string } The server's process, as its record gives it.
---@field projects? { id: string, name: string, root?: string }[] What it serves, once its catalog was read.

---@class marimo.Problem
---@field type string
---@field status? integer
---@field title? string
---@field detail? string
---@field document? marimo.protocol.Document The document as it now is, on a stale precondition.
---@field cell? marimo.protocol.Cell The cell a stale edit named, as it now is.
---@field decisions? marimo.protocol.Decision[] Choices the host needs before it can act.

---@class marimo.Result
---@field ok boolean
---@field status? integer
---@field data? table The decoded body of a successful response.
---@field problem? marimo.Problem The decoded body of a failed response.
---@field message? string Why the request failed, for people.

---@class marimo.Event
---@field name string
---@field data table
---@field id? string The resume cursor.

--- Parse one HTTP/1.1 response as its bytes arrive.
---@param on_head fun(status: integer, headers: table<string, string>)
---@param on_body fun(bytes: string)
---@param on_end fun()
---@return fun(bytes: string) feed
---@return fun() finish Call when the connection closes.
function M.response_parser(on_head, on_body, on_end)
  local buffer, state, remaining, ended = "", "head", nil, false
  local function finish()
    if not ended then
      ended = true
      on_end()
    end
  end
  local function step()
    if state == "head" then
      local stop = buffer:find("\r\n\r\n", 1, true)
      if not stop then return false end
      local head = buffer:sub(1, stop - 1)
      buffer = buffer:sub(stop + 4)
      local headers = {}
      for name, value in head:gmatch("\r\n([^:\r\n]+):%s*([^\r\n]*)") do
        headers[name:lower()] = value
      end
      remaining = tonumber(headers["content-length"])
      local chunked = (headers["transfer-encoding"] or ""):lower():find("chunked", 1, true)
      state = chunked and "size" or "body"
      on_head(tonumber(head:match("^HTTP/1%.%d (%d+)")) or 0, headers)
      return true
    elseif state == "body" then
      local piece = remaining and buffer:sub(1, remaining) or buffer
      buffer = buffer:sub(#piece + 1)
      if #piece > 0 then on_body(piece) end
      if remaining then
        remaining = remaining - #piece
        if remaining == 0 then
          state = "done"
          finish()
        end
      end
      return false
    elseif state == "size" then
      local stop = buffer:find("\r\n", 1, true)
      if not stop then return false end
      remaining = tonumber(buffer:sub(1, stop - 1):match("^%x+"), 16)
      buffer = buffer:sub(stop + 2)
      if remaining == 0 then
        state = "done"
        finish()
        return false
      end
      state = "chunk"
      return true
    elseif state == "chunk" then
      if #buffer < remaining + 2 then return false end
      on_body(buffer:sub(1, remaining))
      buffer = buffer:sub(remaining + 3)
      state = "size"
      return true
    end
    return false
  end
  return function(bytes)
    buffer = buffer .. bytes
    while step() do
    end
  end, finish
end

--- Decode server-sent events as their text arrives.
---@param on_event fun(name: string, data: string, id: string?)
---@return fun(text: string) feed
function M.sse_decoder(on_event)
  local buffer, name, data, id = "", "", {}, nil
  return function(text)
    buffer = buffer .. text
    while true do
      local stop = buffer:find("\n", 1, true)
      if not stop then return end
      local line = buffer:sub(1, stop - 1):gsub("\r$", "")
      buffer = buffer:sub(stop + 1)
      if line == "" then
        if name ~= "" or #data > 0 then on_event(name, table.concat(data, "\n"), id) end
        name, data, id = "", {}, nil
      elseif line:sub(1, 1) ~= ":" then
        local field, value = line:match("^([^:]+):? ?(.*)$")
        if field == "event" then
          name = value
        elseif field == "data" then
          data[#data + 1] = value
        elseif field == "id" then
          id = value
        end
      end
    end
  end
end

--- Replace JSON nulls in place. A null is dropped, except inside the maps
--- listed in `routes.null_maps`, where it becomes `false`.
local function drop_nulls(tbl, in_null_map)
  for key, value in pairs(tbl) do
    if value == vim.NIL then
      if in_null_map then
        tbl[key] = false
      else
        tbl[key] = nil
      end
    elseif type(value) == "table" then
      drop_nulls(value, routes.null_maps[key] == true)
    end
  end
  return tbl
end

---@param text string
---@return table?
function M.decode(text)
  local ok, value = pcall(vim.json.decode, text)
  if ok and type(value) == "table" then return drop_nulls(value, false) end
end

---@param url string
---@return string? address, integer? port, string? base
local function endpoint(url)
  local address, port, base = url:match("^http://(%[::1%]):(%d+)(.*)$")
  if not address then
    address, port, base = url:match("^http://(127%.0%.0%.1):(%d+)(.*)$")
  end
  if not address then return end
  return address == "[::1]" and "::1" or address, tonumber(port), (base:gsub("/$", ""))
end

---@class marimo.RequestSpec
---@field op string An operation id from `routes.operations`.
---@field params? table<string, string> Values for the path template.
---@field query? table<string, string>
---@field headers? table<string, string>
---@field body? table Encoded as JSON. Use `vim.empty_dict()` for `{}`.
---@field timeout_ms? integer

---@param host marimo.Host
---@param spec marimo.RequestSpec
---@return string? head The request line and headers, or nil with a reason.
---@return string body_or_reason
local function build(host, spec)
  local route = routes.operations[spec.op]
  if not route then return nil, "Unknown operation " .. spec.op end
  local address, port, base = endpoint(host.url)
  if not address then return nil, "Host is not on a loopback address" end
  local path = route.path:gsub("{([%w_]+)}", function(name)
    return uri.encode(assert((spec.params or {})[name], "missing " .. name), "rfc2396")
  end)
  if spec.query and next(spec.query) then
    local pairs_ = {}
    for name, value in pairs(spec.query) do
      pairs_[#pairs_ + 1] = name .. "=" .. uri.encode(value, "rfc2396")
    end
    table.sort(pairs_)
    path = path .. "?" .. table.concat(pairs_, "&")
  end
  local body = spec.body and vim.json.encode(spec.body) or ""
  local lines = {
    ("%s %s%s HTTP/1.1"):format(route.method, base, path),
    ("Host: %s:%d"):format(address == "::1" and "[::1]" or address, port),
    "Authorization: Bearer " .. host.token,
    "Connection: close",
  }
  if route.method ~= "GET" then
    lines[#lines + 1] = "Content-Length: " .. #body
    if spec.body then lines[#lines + 1] = "Content-Type: application/json" end
  end
  for name, value in pairs(spec.headers or {}) do
    lines[#lines + 1] = name .. ": " .. value
  end
  return table.concat(lines, "\r\n") .. "\r\n\r\n", body
end

---@class marimo.Connection
---@field close fun()

--- Open a connection, send one request, and feed the response to `parse`.
---@param host marimo.Host
---@param payload string
---@param feed fun(bytes: string)
---@param closed fun(err: string?) Called once, when the connection ends.
---@return marimo.Connection
local function connect(host, payload, feed, closed)
  local address, port = endpoint(host.url)
  assert(address and port, "host is not on a loopback address") -- `build` already checked
  local socket = assert(uv.new_tcp())
  local done = false
  local function finish(err)
    if done then return end
    done = true
    if not socket:is_closing() then socket:close() end
    closed(err)
  end
  socket:connect(address, port, function(err)
    if err then return finish(err) end
    socket:write(payload)
    socket:read_start(function(read_err, bytes)
      if read_err then return finish(read_err) end
      if not bytes then return finish() end
      feed(bytes)
    end)
  end)
  return { close = function() finish("closed") end }
end

local function idempotency_key()
  return ("nvim-%x-%x"):format(uv.hrtime(), math.random(0, 0xffffff))
end

--- Send one request and decode its JSON reply.
---@param host marimo.Host
---@param spec marimo.RequestSpec
---@param callback fun(result: marimo.Result)
---@return marimo.Connection?
function M.request(host, spec, callback)
  local replied = false
  local function reply(result)
    if replied then return end
    replied = true
    vim.schedule(function() callback(result) end)
  end
  spec = vim.tbl_extend("force", {}, spec)
  spec.headers = vim.tbl_extend("keep", spec.headers or {}, { ["Idempotency-Key"] = idempotency_key() })
  local head, body = build(host, spec)
  if not head then
    reply({ ok = false, message = body })
    return
  end
  local status, chunks = nil, {}
  local feed, finish = M.response_parser(function(code) status = code end, function(bytes)
    chunks[#chunks + 1] = bytes
  end, function()
    local data = M.decode(table.concat(chunks))
    if status and status < 300 then
      reply({ ok = true, status = status, data = data or {} })
    else
      local problem = data or {}
      local why = problem.detail or problem.title or ("HTTP " .. tostring(status))
      reply({ ok = false, status = status, problem = problem, message = why })
    end
  end)
  local connection
  local timer = assert(uv.new_timer())
  local function stop_timer()
    if not timer:is_closing() then timer:close() end
  end
  connection = connect(host, head .. body, feed, function(err)
    stop_timer()
    if status then
      finish()
    else
      reply({ ok = false, message = err and ("Host unreachable: " .. err) or "Host closed the connection" })
    end
  end)
  timer:start(spec.timeout_ms or 30000, 0, function()
    reply({ ok = false, message = "Timed out waiting for the host" })
    connection.close()
  end)
  return connection
end

---@class marimo.StreamSpec
---@field op "events"|"notebook.events"
---@field params? table<string, string>
---@field kinds? string[]
---@field cursor? string Resume after this event.

--- Follow an event stream. `on_events` receives each batch in order.
---@param host marimo.Host
---@param spec marimo.StreamSpec
---@param on_events fun(events: marimo.Event[])
---@param on_close fun(err: string?)
---@return marimo.Connection?
function M.stream(host, spec, on_events, on_close)
  local head, reason = build(host, {
    op = spec.op,
    params = spec.params,
    query = spec.kinds and { kinds = table.concat(spec.kinds, ",") } or nil,
    headers = {
      Accept = "text/event-stream",
      ["Marimo-Attachment-Name"] = "Neovim",
      ["Marimo-Attachment-Kind"] = "client",
      ["Last-Event-ID"] = spec.cursor,
    },
  })
  if not head then
    vim.schedule(function() on_close(reason) end)
    return
  end
  local status, failure, batch = nil, {}, nil
  local decode = M.sse_decoder(function(name, data, id)
    batch[#batch + 1] = { name = name, data = M.decode(data) or {}, id = id }
  end)
  local feed = M.response_parser(function(code) status = code end, function(bytes)
    if status ~= 200 then
      failure[#failure + 1] = bytes
      return
    end
    batch = {}
    decode(bytes)
    if #batch > 0 then
      local events = batch
      vim.schedule(function() on_events(events) end)
    end
  end, function() end)
  return connect(host, head, feed, function(err)
    if status and status ~= 200 then
      local problem = M.decode(table.concat(failure)) or {}
      err = problem.detail or problem.title or ("HTTP " .. status)
    end
    vim.schedule(function() on_close(err ~= "closed" and (err or "Host disconnected") or nil) end)
  end)
end

return M
