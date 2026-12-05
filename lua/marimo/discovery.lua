-- Find marimo hosts on this machine and list the notebooks they serve.
--
-- A host publishes a record under `<state>/marimo/hosts-v1/`. A record grants
-- access to the host, so `hosts()` trusts one only when the directory and the
-- file are private to this user, the URL is a loopback address, and the
-- process that wrote it is still the one running.

local uv = vim.uv
local client = require("marimo.protocol.client")

local M = {}

---@class marimo.Book A notebook advertised in one host's catalog.
---@field host marimo.Host
---@field id string Notebook ID scoped to this host.
---@field name string
---@field path string Path relative to the project, or the name.
---@field file? string Absolute source path when the catalog provides a project root and notebook path.
---@field project string The project's name.
---@field project_id? string
---@field root? string The project's directory.
---@field modified_at? string When the file last changed, as the host last said.
---@field runtime string Kernel status. "offline" means the host lists the notebook without a runtime.
---@field kernel? { version?: string, created_at?: string } About the runtime, when there is one.
---@field operations string[]

---@return string
function M.directory()
  local state = vim.env.XDG_STATE_HOME
  if not state or vim.trim(state) == "" then state = vim.fs.joinpath(uv.os_homedir(), ".local", "state") end
  return vim.fs.joinpath(state, "marimo", "hosts-v1")
end

local function private(stat)
  return stat.uid == uv.getuid() and bit.band(stat.mode, 63) == 0 -- no group or other bits
end

--- Seconds since the epoch for a UTC calendar time.
local function epoch(year, month, day, hour, minute, second)
  local y = month <= 2 and year - 1 or year
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * (month + (month > 2 and -3 or 9)) + 2) / 5) + day - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return (era * 146097 + doe - 719468) * 86400 + hour * 3600 + minute * 60 + second
end

local months = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }

--- Whether the process that wrote a record is still running.
---@param process { pid: integer, started_at: string }
local function running(process)
  local result = vim
    .system({ "/bin/ps", "-p", tostring(process.pid), "-o", "lstart=", "-o", "stat=" }, {
      text = true,
      env = { LC_ALL = "C", TZ = "UTC" },
    })
    :wait(1000)
  if result.code ~= 0 then return false end
  -- "Tue Dec  1 15:21:40 2026 S"
  local month, day, hour, minute, second, year, state =
    result.stdout:match("^%a+ (%a+) +(%d+) (%d+):(%d+):(%d+) (%d+)%s+(%S+)")
  if not month or state:match("^[ZX]") then return false end
  local started = epoch(tonumber(year), months[month], tonumber(day), tonumber(hour), tonumber(minute), tonumber(second))
  local y, mo, d, h, mi, s = process.started_at:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):([%d%.]+)Z$")
  if not y then return false end
  local claimed = epoch(tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s))
  return math.abs(started - claimed) < 1 -- ps reports whole seconds
end

local function loopback(url)
  return type(url) == "string"
    and not url:find("[%s\\?#@]")
    and (
      url:match("^http://127%.0%.0%.1:%d+/")
      or url:match("^http://127%.0%.0%.1:%d+$")
      or url:match("^http://%[::1%]:%d+/")
      or url:match("^http://%[::1%]:%d+$")
    ) ~= nil
end

---@param path string
---@return table?
local function read_record(path)
  -- Never read through a symlink substituted for the record, nor block on a
  -- FIFO. libuv does not expose O_NOFOLLOW, so compare the opened file with
  -- what lstat saw: a link swapped in between has a different inode.
  local seen = uv.fs_lstat(path)
  if not seen or seen.type ~= "file" or not private(seen) then return end
  local fd = uv.fs_open(path, bit.bor(uv.constants.O_RDONLY, uv.constants.O_NONBLOCK), 0)
  if not fd then return end
  local stat = uv.fs_fstat(fd)
  local same = stat and stat.type == "file" and stat.ino == seen.ino and stat.dev == seen.dev and private(stat)
  local text = same and uv.fs_read(fd, 65537, 0)
  uv.fs_close(fd)
  if not text or #text > 65536 then return end
  local ok, record = pcall(vim.json.decode, text)
  if not ok or type(record) ~= "table" or record.version ~= 1 then return end
  local process = record.process
  if type(record.token) ~= "string" or record.token == "" or not loopback(record.url) then return end
  if type(process) ~= "table" or type(process.pid) ~= "number" or type(process.started_at) ~= "string" then return end
  return record
end

--- The hosts running on this machine. Invalid and stale records are skipped.
---@return marimo.Host[]
function M.hosts()
  local directory = M.directory()
  local original = uv.fs_lstat(directory)
  if not original or original.type ~= "directory" or not private(original) then return {} end
  local hosts = {}
  for name, kind in vim.fs.dir(directory) do
    if kind == "file" and name:match("%.json$") then
      local record = read_record(vim.fs.joinpath(directory, name))
      -- Do not trust records if the directory was replaced during the scan.
      local current = uv.fs_lstat(directory)
      if not current or current.ino ~= original.ino or current.dev ~= original.dev or not private(current) then
        return {}
      end
      if record and running(record.process) then
        hosts[#hosts + 1] = {
          key = name,
          name = record.name or "marimo",
          url = record.url,
          token = record.token,
          process = record.process,
        }
      end
    end
  end
  return hosts
end

--- How long a host is given to exit once asked to.
M.stop_timeout_ms = 5000

--- Ask a host's server to exit, and report whether it did. Nothing in the
--- protocol stops a host, so this signals its process: the one that wrote
--- the record, and only while it is still that one, since a process id alone
--- may have passed to something else.
---@param host marimo.Host
---@param callback fun(stopped: boolean, reason: string?)
function M.stop(host, callback)
  local process = host.process
  if not process or not running(process) then return vim.schedule(function() callback(true) end) end
  local ok, err = uv.kill(process.pid, "sigterm")
  if ok ~= 0 then return vim.schedule(function() callback(false, err or "could not signal the host") end) end
  local timer, waited = assert(uv.new_timer()), 0
  timer:start(100, 100, vim.schedule_wrap(function()
    if timer:is_closing() then return end
    waited = waited + 100
    local gone = not running(process)
    if not gone and waited < M.stop_timeout_ms then return end
    timer:close()
    callback(gone, not gone and "it is still running" or nil)
  end))
end

local KINDS = { "project", "notebook", "runtime" }

--- What one host's catalog stream has said so far.
---@param host marimo.Host
local function reading(host)
  local records = { project = {}, notebook = {}, runtime = {} }
  local self = {}

  --- Take in a batch of events.
  ---@param events marimo.Event[]
  ---@return boolean ready Whether the batch ended the host's snapshot.
  function self.apply(events)
    local ready = false
    for _, event in ipairs(events) do
      local removed = event.name:match("^(%a+)%.removed$")
      if records[event.name] then
        local object = event.data[event.name]
        if type(object) == "table" and object.id then records[event.name][object.id] = object end
      elseif removed and records[removed] then
        -- A removal takes with it what the object owned.
        local id = event.data.id
        records[removed][id] = nil
        if removed == "project" then
          for key, notebook in pairs(records.notebook) do
            if notebook.project_id == id then records.notebook[key] = nil end
          end
        end
        for key, runtime in pairs(records.runtime) do
          if not records.notebook[runtime.notebook_id] then records.runtime[key] = nil end
        end
      elseif event.name == "reset" then
        records = { project = {}, notebook = {}, runtime = {} }
      elseif event.name == "ready" then
        ready = true
      end
    end
    return ready
  end

  --- The notebooks as of now. Also gives the host its projects, since a
  --- project can have no notebooks.
  ---@return marimo.Book[]
  function self.books()
    local status, kernel = {}, {}
    for _, runtime in pairs(records.runtime) do
      status[runtime.notebook_id] = runtime.state.status
      kernel[runtime.notebook_id] = {
        version = type(runtime.marimo_version) == "string" and runtime.marimo_version or nil,
        created_at = type(runtime.created_at) == "string" and runtime.created_at or nil,
      }
    end
    local books = {}
    for _, notebook in pairs(records.notebook) do
      local project = records.project[notebook.project_id] or {}
      books[#books + 1] = {
        host = host,
        id = notebook.id,
        name = notebook.name,
        path = notebook.path or notebook.name,
        file = project.root and notebook.path and vim.fs.joinpath(project.root, notebook.path) or nil,
        project = project.name or "",
        project_id = notebook.project_id,
        root = project.root or nil,
        modified_at = notebook.modified_at or nil,
        runtime = status[notebook.id] or "offline",
        kernel = kernel[notebook.id],
        operations = notebook.operations,
      }
    end
    host.projects = {}
    for _, project in pairs(records.project) do
      host.projects[#host.projects + 1] = { id = project.id, name = project.name, root = project.root or nil }
    end
    return books
  end

  return self
end

---@param a marimo.Book
---@param b marimo.Book
local function in_order(a, b) return a.project .. a.path .. a.host.key < b.project .. b.path .. b.host.key end

--- Read one host's catalog snapshot.
---@param host marimo.Host
---@param callback fun(books: marimo.Book[]?, err: string?)
local function catalog(host, callback)
  local reader = reading(host)
  local connection, finished
  local function finish(books, err)
    if finished then return end
    finished = true
    if connection then connection.close() end
    callback(books, err)
  end
  connection = client.stream(host, { op = "events", kinds = KINDS }, function(events)
    if reader.apply(events) then finish(reader.books()) end
  end, function(err) finish(nil, err or "Host closed the catalog stream") end)
  vim.defer_fn(function() finish(nil, "Timed out reading the host catalog") end, M.settle_ms)
end

--- How long a host is given to send its catalog.
M.settle_ms = 8000

--- How long after a catalog stream closes it is opened again, at first.
--- Each failure in a row doubles the wait, up to `retry_max_ms`.
M.retry_ms = 1000
M.retry_max_ms = 8000

--- How often the directory of host records is looked for while it does not exist.
M.look_ms = 2000

---@class marimo.Watch
---@field refresh fun() Look for hosts again now, and reopen any stream that is waiting to.
---@field close fun()

--- Follow every running host until closed: `on_change` is given the
--- notebooks, the errors and the hosts each time any of them changes. A
--- host's catalog stream stays open, so a kernel that starts or a notebook
--- that is made shows without asking; the directory of host records is
--- watched, so a host that starts shows too; and a stream that closes is
--- how a host that died is noticed.
---@param on_change fun(books: marimo.Book[], errors: string[], hosts: marimo.Host[])
---@return marimo.Watch
function M.watch(on_change)
  ---@class marimo.Followed
  ---@field host marimo.Host
  ---@field books marimo.Book[]
  ---@field err? string
  ---@field settled boolean Its catalog was read, or could not be.
  ---@field wait integer Before its stream is opened again.
  ---@field token? table The stream that is open or opening.
  ---@field connection? marimo.Connection
  local followed = {} ---@type table<string, marimo.Followed>
  local closed, begun, due, scanning = false, false, false, false
  local watcher ---@type uv.uv_fs_event_t?
  local looker = assert(uv.new_timer())
  local scan

  --- Report, once for all that changed since the last time round the loop.
  local function changed()
    if due or closed then return end
    due = true
    vim.schedule(function()
      due = false
      if closed then return end
      local books, errors, hosts = {}, {}, {}
      for _, entry in pairs(followed) do
        if entry.settled then
          hosts[#hosts + 1] = entry.host
          vim.list_extend(books, entry.books)
          errors[#errors + 1] = entry.err
        elseif not begun then
          return -- the first report waits for every host found at the start
        end
      end
      begun = true
      table.sort(books, in_order)
      table.sort(hosts, function(a, b) return a.key < b.key end)
      on_change(books, errors, hosts)
    end)
  end

  ---@param entry marimo.Followed
  local function follow(entry)
    if closed or entry.token or followed[entry.host.key] ~= entry then return end
    local token, reader, ready = {}, reading(entry.host), false
    entry.token = token
    local function ended(err)
      if entry.token ~= token then return end
      entry.token = nil
      if entry.connection then entry.connection.close() end
      entry.connection = nil
      if closed or followed[entry.host.key] ~= entry then return end
      entry.err, entry.settled = err or "Host closed the catalog stream", true
      local wait = entry.wait
      entry.wait = math.min(wait * 2, M.retry_max_ms)
      scan() -- a host that died is dropped here, and is not tried again
      vim.defer_fn(function() follow(entry) end, wait)
    end
    entry.connection = client.stream(entry.host, { op = "events", kinds = KINDS }, function(events)
      if entry.token ~= token then return end
      if reader.apply(events) then ready = true end
      if ready then
        entry.books, entry.err, entry.settled, entry.wait = reader.books(), nil, true, M.retry_ms
        changed()
      end
    end, ended)
    vim.defer_fn(function()
      if not ready then ended("Timed out reading the host catalog") end
    end, M.settle_ms)
  end

  ---@param entry marimo.Followed
  local function drop(entry)
    entry.token = nil
    if entry.connection then entry.connection.close() end
    entry.connection = nil
    followed[entry.host.key] = nil
  end

  scan = function()
    if closed or scanning then return end
    scanning = true
    local seen = {}
    for _, host in ipairs(M.hosts()) do
      seen[host.key] = true
      local entry = followed[host.key] ---@type marimo.Followed?
      -- A record rewritten by another process is another host.
      if entry and (entry.host.url ~= host.url or (entry.host.process or {}).pid ~= (host.process or {}).pid) then
        drop(entry)
        entry = nil
      end
      if not entry then
        entry = { host = host, books = {}, settled = false, wait = M.retry_ms }
        followed[host.key] = entry
        follow(entry)
      end
    end
    for key, entry in pairs(followed) do
      if not seen[key] then drop(entry) end
    end
    scanning = false
    changed()
  end

  --- Watch the directory of records, once there is one.
  local soon = false
  local function look()
    if closed or watcher then return end
    local directory = M.directory()
    if not uv.fs_stat(directory) then return end
    watcher = uv.new_fs_event()
    local started = watcher and watcher:start(directory, {}, function(err)
      if err then -- the directory went away; look for it again
        if watcher then watcher:close() end
        watcher = nil
      end
      -- A record is written in more than one step, so wait for the last.
      if soon then return end
      soon = true
      vim.defer_fn(function()
        soon = false
        scan()
      end, 100)
    end)
    if watcher and not started then
      watcher:close()
      watcher = nil
    end
  end
  looker:start(M.look_ms, M.look_ms, function()
    if watcher then return end
    vim.schedule(function()
      look()
      if watcher then scan() end
    end)
  end)

  look()
  scan()
  return {
    refresh = function()
      for _, entry in pairs(followed) do
        entry.wait = M.retry_ms
        follow(entry)
      end
      scan()
    end,
    close = function()
      if closed then return end
      closed = true
      for _, entry in pairs(followed) do
        drop(entry)
      end
      if watcher then watcher:close() end
      watcher = nil
      looker:stop()
      looker:close()
    end,
  }
end

--- Read one catalog snapshot from each discovered host. Entries from
--- different hosts can refer to the same file.
--- Catalog errors are reported alongside the entries that could be read.
---@param callback fun(books: marimo.Book[], errors: string[], hosts: marimo.Host[])
function M.notebooks(callback)
  local hosts = M.hosts()
  local books, errors, waiting = {}, {}, #hosts
  if waiting == 0 then return vim.schedule(function() callback(books, errors, hosts) end) end
  for _, host in ipairs(hosts) do
    catalog(host, function(found, err)
      vim.list_extend(books, found or {})
      errors[#errors + 1] = err
      waiting = waiting - 1
      if waiting == 0 then
        table.sort(books, in_order)
        callback(books, errors, hosts)
      end
    end)
  end
end

return M
