-- Stopping a host, against real processes: a host is its server's process,
-- and the record's start time is what tells that process from a later one
-- that was given the same id.
local t = require("helpers")
local discovery = require("marimo.discovery")

--- Start a process that waits, and describe it as a host's record would.
---@return { pid: integer, started_at: string } process
---@return fun(): boolean alive
local function sleeper()
  local job = vim.system({ "sleep", "300" })
  local shown = vim.system({ "/bin/ps", "-p", tostring(job.pid), "-o", "lstart=" }, { text = true, env = { LC_ALL = "C", TZ = "UTC" } }):wait()
  local month, day, clock, year = shown.stdout:match("^%a+ (%a+) +(%d+) (%S+) (%d+)")
  local months = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }
  local started_at = ("%s-%02d-%02dT%sZ"):format(year, months[month], tonumber(day), clock)
  return { pid = job.pid, started_at = started_at }, function()
    vim.wait(100, function() return job:is_closing() end, 10) -- let its exit be noticed
    return not job:is_closing()
  end
end

---@param process table
---@return boolean stopped
---@return string? reason
local function stop(process)
  local stopped, reason, done
  discovery.stop({ key = "h.json", name = "marimo", url = "", token = "", process = process }, function(...)
    stopped, reason, done = ...
    done = true
  end)
  vim.wait(discovery.stop_timeout_ms + 2000, function() return done end, 20)
  return stopped, reason
end

--- Watch made-up hosts. Each host's catalog stream is a pair of functions
--- the test calls: `say` to send events, `hang_up` to close the stream.
--- Returns what was reported, the streams by host key, and the watch.
local function watching(hosts)
  local client = require("marimo.protocol.client")
  local real = { hosts = discovery.hosts, stream = client.stream, directory = discovery.directory }
  local reports, streams, opened = {}, {}, {}
  discovery.hosts = function() return vim.deepcopy(hosts.list) end
  discovery.directory = function() return "/nonexistent/marimo-hosts" end
  client.stream = function(host, _, on_events, on_close)
    opened[#opened + 1] = host.key
    local open = true
    streams[host.key] = {
      say = function(events) on_events(events) end,
      hang_up = function() if open then on_close("gone") end end,
    }
    return { close = function() open = false end }
  end
  local watch = discovery.watch(function(books, errors, found)
    reports[#reports + 1] = {
      hosts = vim.tbl_map(function(host) return host.key end, found),
      books = vim.tbl_map(function(book) return book.path .. ":" .. book.runtime end, books),
      errors = errors,
    }
  end)
  local function settle() vim.wait(60, function() return false end, 5) end
  return reports, streams, watch, settle, opened, function()
    watch.close()
    discovery.hosts, client.stream, discovery.directory = real.hosts, real.stream, real.directory
  end
end

local function host(key, pid) return { key = key, name = "marimo", url = "http://127.0.0.1:1/", token = "", process = { pid = pid, started_at = "" } } end
local function event(name, data) return { name = name, data = data } end
local project = event("project", { project = { id = "p", name = "work", root = "/work" } })
local function notebook(id) return event("notebook", { notebook = { id = id, project_id = "p", name = id, path = id, operations = {} } }) end
local function runtime(id, of, status) return event("runtime", { runtime = { id = id, notebook_id = of, state = { status = status } } }) end

return {
  ["a watch reports once every host found has sent its catalog, then each time one says more"] = function()
    local hosts = { list = { host("a.json", 1), host("b.json", 2) } }
    local reports, streams, _, settle, _, done = watching(hosts)
    streams["a.json"].say({ project, notebook("x.py"), event("ready", {}) })
    settle()
    t.eq(0, #reports, "one host has not answered yet")
    streams["b.json"].say({ project, notebook("y.py"), event("ready", {}) })
    settle()
    t.eq({ { hosts = { "a.json", "b.json" }, books = { "x.py:offline", "y.py:offline" }, errors = {} } }, reports)
    streams["a.json"].say({ runtime("r", "x.py", "starting") })
    streams["a.json"].say({ runtime("r", "x.py", "ready") })
    settle()
    t.eq({ 2, { "x.py:ready", "y.py:offline" } }, { #reports, reports[2].books }, "what arrives together is reported together")
    streams["a.json"].say({ event("notebook.removed", { id = "x.py" }) })
    settle()
    t.eq({ "y.py:offline" }, reports[3].books, "a notebook that is removed goes, with its kernel")
    done()
  end,

  ["a host that appears is followed, and one whose stream closes is dropped if it is gone, or tried again"] = function()
    local hosts = { list = { host("a.json", 1) } }
    local retry = discovery.retry_ms
    discovery.retry_ms = 20
    local reports, streams, watch, settle, opened, done = watching(hosts)
    streams["a.json"].say({ project, notebook("x.py"), event("ready", {}) })
    settle()
    hosts.list[2] = host("b.json", 2)
    watch.refresh() -- what a change in the directory of records does
    streams["b.json"].say({ project, notebook("y.py"), event("ready", {}) })
    settle()
    t.eq({ "a.json", "b.json" }, reports[#reports].hosts)
    -- b's stream closes while its record is still there: it is kept, with the reason, and tried again.
    streams["b.json"].hang_up()
    settle()
    t.eq({ { "a.json", "b.json" }, { "gone" }, { "a.json", "b.json", "b.json" } }, { reports[#reports].hosts, reports[#reports].errors, opened })
    streams["b.json"].say({ project, notebook("y.py"), runtime("r", "y.py", "ready"), event("ready", {}) })
    settle()
    t.eq({ { "x.py:offline", "y.py:ready" }, {} }, { reports[#reports].books, reports[#reports].errors })
    -- a's process dies: its stream closes and its record no longer counts.
    table.remove(hosts.list, 1)
    streams["a.json"].hang_up()
    settle()
    t.eq({ { "b.json" }, { "y.py:ready" }, 3 }, { reports[#reports].hosts, reports[#reports].books, #opened }, "and it is not tried again")
    discovery.retry_ms = retry
    done()
  end,

  ["a closed watch reports nothing more"] = function()
    local hosts = { list = { host("a.json", 1) } }
    local reports, streams, watch, settle, _, done = watching(hosts)
    streams["a.json"].say({ project, event("ready", {}) })
    settle()
    watch.close()
    streams["a.json"].say({ notebook("x.py") })
    streams["a.json"].hang_up()
    settle()
    t.eq(1, #reports)
    done()
  end,

  ["stopping a host ends the process its record names"] = function()
    local process, alive = sleeper()
    t.eq(true, alive())
    t.eq({ true }, { stop(process) })
    t.eq(false, alive())
  end,

  ["a record is read whether or not its URL has a path"] = function()
    local process = sleeper()
    local directory = vim.fn.tempname()
    assert(vim.uv.fs_mkdir(directory, tonumber("700", 8)))
    local urls = {
      ["bare.json"] = "http://127.0.0.1:52816",
      ["path.json"] = "http://127.0.0.1:2718/api/marimo/v1",
      ["ipv6.json"] = "http://[::1]:9000",
      ["junk.json"] = "http://127.0.0.1:52816abc",
      ["remote.json"] = "http://10.0.0.1:52816",
    }
    for name, url in pairs(urls) do
      local path = vim.fs.joinpath(directory, name)
      local record = { version = 1, name = "akan", url = url, token = "t", process = process }
      vim.fn.writefile({ vim.json.encode(record) }, path)
      vim.uv.fs_chmod(path, tonumber("600", 8))
    end
    local real = discovery.directory
    discovery.directory = function() return directory end
    local found = vim.tbl_map(function(host) return host.key end, discovery.hosts())
    discovery.directory = real
    table.sort(found)
    t.eq({ "bare.json", "ipv6.json", "path.json" }, found, "a loopback URL may end at its port")
    vim.uv.kill(process.pid, "sigkill")
    vim.fn.delete(directory, "rf")
  end,

  ["a process that only shares the record's id is left alone"] = function()
    local process, alive = sleeper()
    -- The record is of an earlier process, which had this id before.
    local earlier = { pid = process.pid, started_at = "2001-01-01T00:00:00Z" }
    t.eq({ true }, { stop(earlier) }, "the host it named is gone already")
    t.eq(true, alive(), "and its successor was not signalled")
    vim.uv.kill(process.pid, "sigkill")
  end,
}
