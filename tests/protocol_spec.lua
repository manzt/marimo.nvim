local t = require("helpers")
local client = require("marimo.protocol.client")

local function parse(pieces)
  local seen = { body = {} }
  local feed, finish = client.response_parser(function(status, headers)
    seen.status, seen.headers = status, headers
  end, function(bytes) seen.body[#seen.body + 1] = bytes end, function() seen.ended = (seen.ended or 0) + 1 end)
  for _, piece in ipairs(pieces) do
    feed(piece)
  end
  finish()
  seen.body = table.concat(seen.body)
  return seen
end

return {
  ["a response with a length ends at that length"] = function()
    local seen = parse({ "HTTP/1.1 409 Conflict\r\nContent-Type: application/problem+json\r\nContent-Len", "gth: 7\r\n\r\n{\"a\"", ":1}" })
    t.eq(409, seen.status)
    t.eq("application/problem+json", seen.headers["content-type"])
    t.eq('{"a":1}', seen.body)
    t.eq(1, seen.ended, "ends once")
  end,

  ["chunks may be split anywhere"] = function()
    local raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
    for size = 1, 7 do
      local pieces = {}
      for at = 1, #raw, size do
        pieces[#pieces + 1] = raw:sub(at, at + size - 1)
      end
      t.eq("hello world", parse(pieces).body, "split every " .. size)
    end
  end,

  ["events carry their name, data and cursor"] = function()
    local events = {}
    local feed = client.sse_decoder(function(name, data, id) events[#events + 1] = { name, data, id } end)
    feed(": keep-alive\n\nevent: cell\ndata: {\"a\":\n")
    feed("data: 1}\n\nevent: ready\nid: c7\ndata: {}\r\n\r\n")
    t.eq({ { "cell", '{"a":\n1}' }, { "ready", "{}", "c7" } }, events)
  end,

  ["a null is dropped, except where it means something"] = function()
    local decoded = client.decode('{"code":null,"state":{"depends_on":{"x":null,"y":{"execution_id":"e1","update":0}}}}')
    t.eq(nil, decoded.code)
    t.eq({ x = false, y = { execution_id = "e1", update = 0 } }, decoded.state.depends_on)
  end,
}
