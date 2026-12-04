-- The :Marimo menu: every notebook on this machine's hosts, in a window of
-- its own, laid out the way mason.nvim lays out its packages. The window has
-- one size whatever it shows. There are two lists, each under a heading with
-- a count: the notebooks with a kernel, then the rest. Enter shows what is
-- known about a notebook in place. A letter acts on the row under the cursor,
-- `<C-f>` narrows both lists to one host, and `?` lists the keys.

local api = vim.api
local client = require("marimo.protocol.client")
local config = require("marimo.config")
local discovery = require("marimo.discovery")
local effects = require("marimo.effects")

local M = {}

local ns = api.nvim_create_namespace("marimo-picker")

--- The window's share of the editor, and the widest it gets.
M.size = { width = 0.8, height = 0.8, max_width = 100 }

--- How much of the editor behind the menu shows through its backdrop, in
--- percent. 100 leaves the editor as it is.
M.backdrop = 60

-- Preferred picker bindings. A row hint uses the same key as the action.
local shortcuts = {
  help = { key = "?", desc = "Toggle help" },
  details = { key = "<CR>", desc = "Toggle notebook details" },
  edit = { key = "e", desc = "Edit notebook" },
  start = { key = "s", desc = "Start kernel" },
  stop = { key = "X", desc = "Stop kernel or host" },
  restart = { key = "R", desc = "Restart kernel" },
  filter = { key = "<C-f>", desc = "Apply host filter" },
  escape = { key = "<Esc>", desc = "Clear host filter or close window" },
  refresh = { key = "r", desc = "Look for hosts again" },
  close = { key = "q", desc = "Close window" },
}

-- In display order. Stop and Escape each have a second meaning in context.
local help = {
  shortcuts.help, shortcuts.details, shortcuts.edit, shortcuts.start,
  { key = shortcuts.stop.key, desc = "Stop kernel" }, shortcuts.restart, shortcuts.filter,
  { key = shortcuts.escape.key, desc = "Clear host filter" },
  { key = shortcuts.stop.key, desc = "Stop host, on the filter's line" },
  shortcuts.refresh, shortcuts.close, { key = shortcuts.escape.key, desc = shortcuts.close.desc },
}

---@class marimo.ui.PickerRow
---@field kind "host"|"notebook" A host's row is the line that says the list is narrowed to it.
---@field key string Tells the row from the others, across redraws.
---@field host marimo.Host
---@field book? marimo.Book The notebook, on a notebook's row.
---@field col integer Where the row's text starts.

---@class marimo.ui.Picker
---@field buf integer
---@field win integer
---@field backdrop? integer The window that dims the editor behind.
---@field books marimo.Book[]
---@field hosts marimo.Host[]
---@field errors string[]
---@field loading boolean
---@field help boolean Showing the keys, not the list.
---@field left? string The row the cursor was on when the help took the list's place.
---@field expanded? string The notebook row whose details show. One at a time.
---@field rows table<integer, marimo.ui.PickerRow> By line.
---@field filter? string The key of the one host whose notebooks show.
---@field picking? boolean A host is being chosen in a picker, which may take the focus for a while.
---@field watch? marimo.Watch Follows the hosts while the menu is open.
---@field ask? { key: string, lines: string[] } A question, or a note, under one row.

local function highlights()
  local links = {
    MarimoPickerTitle = "IncSearch",
    MarimoPickerTitleHelp = "Search",
    MarimoPickerHeading = "Title",
    MarimoPickerReady = "DiagnosticOk",
    MarimoPickerDim = "Comment",
    MarimoPickerKey = "Special",
    MarimoPickerAsk = "WarningMsg",
  }
  for name, link in pairs(links) do
    api.nvim_set_hl(0, name, { link = link, default = true })
  end
  api.nvim_set_hl(0, "MarimoPickerBold", { bold = true, default = true })
  api.nvim_set_hl(0, "MarimoPickerBackdrop", { bg = "#000000", default = true })
end

--- Whether a notebook has a kernel.
---@param book marimo.Book
local function live(book) return book.runtime == "starting" or book.runtime == "ready" or book.runtime == "stopping" end

--- Live notebooks first, then the most recently changed.
---@param a marimo.Book
---@param b marimo.Book
local function before(a, b)
  if live(a) ~= live(b) then return live(a) end
  if (a.modified_at or "") ~= (b.modified_at or "") then return (a.modified_at or "") > (b.modified_at or "") end
  if a.path ~= b.path then return a.path < b.path end
  return a.host.key < b.host.key
end

--- What each host is called in the list: the directory it serves, by name,
--- since that is what tells one host from another to the person who started
--- them. Two hosts serving one directory get their ports as well.
---@param menu marimo.ui.Picker
---@return table<string, string> label By host key.
local function labels(menu)
  local named, count = {}, {}
  for _, host in ipairs(menu.hosts) do
    local names = {}
    for _, project in ipairs(host.projects or {}) do
      if project.root then names[#names + 1] = project.name end
    end
    table.sort(names)
    named[host.key] = #names > 0 and table.concat(names, ", ") or host.name
    count[named[host.key]] = (count[named[host.key]] or 0) + 1
  end
  for _, host in ipairs(menu.hosts) do
    local port = (host.url or ""):match(":(%d+)/?")
    if count[named[host.key]] > 1 and port then named[host.key] = ("%s :%s"):format(named[host.key], port) end
  end
  return named
end

--- The grid every line sits on. A heading starts at one column, and a
--- notebook's marker one step in. A name follows its marker. The second
--- column starts where the longest name allows, the same for every row of the
--- menu, a gutter on.
local GRID = {
  heading = 2,
  notebook = 4,
  gutter = 3,
  widest = 44, -- a name that would put the second column past this is left out of the reckoning
}

--- Where the window goes. Its size follows the editor's, never what it shows.
---@return table config
local function geometry()
  local lines, columns = vim.o.lines - vim.o.cmdheight, vim.o.columns
  local width = math.max(20, math.min(M.size.max_width, math.floor(columns * M.size.width)))
  local height = math.max(3, math.floor(lines * M.size.height))
  return {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((lines - height) / 2)),
    col = math.max(0, math.floor((columns - width) / 2)),
  }
end

--- The lines that hold rows, in order.
---@param menu marimo.ui.Picker
---@return integer[]
local function row_lines(menu)
  local at = vim.tbl_keys(menu.rows)
  table.sort(at)
  return at
end

--- A time the host gave, in the minutes people read.
---@param stamp string?
---@return string?
local function when(stamp)
  local date, time = (stamp or ""):match("^(%d+-%d+-%d+)T(%d+:%d+)")
  return date and ("%s %s UTC"):format(date, time) or nil
end

--- A host by its own name and its port, which no two hosts share.
---@param host marimo.Host
---@return string
local function identity(host)
  local port = (host.url or ""):match(":(%d+)/?")
  return port and ("%s :%s"):format(host.name, port) or host.name
end

--- Draw the menu.
---@param menu marimo.ui.Picker
local function render(menu)
  if not api.nvim_buf_is_valid(menu.buf) then return end
  local ask = menu.ask
  local was = api.nvim_win_is_valid(menu.win) and menu.rows[api.nvim_win_get_cursor(menu.win)[1]]
  -- The help has no rows, so the row the cursor left is kept for the way back.
  if was then menu.left = was.key end
  local back = was and was.key or menu.left
  local width = api.nvim_win_is_valid(menu.win) and api.nvim_win_get_width(menu.win) or 80
  local lines, marks = {}, {}
  --- Add a line made of pieces, each with its highlight.
  ---@param indent integer
  ---@param pieces { [1]: string, [2]: string? }[]
  local function put(indent, pieces)
    local text = (" "):rep(indent)
    for _, piece in ipairs(pieces) do
      if piece[2] and piece[1] ~= "" then marks[#marks + 1] = { #lines, #text, #text + #piece[1], piece[2] } end
      text = text .. piece[1]
    end
    lines[#lines + 1] = text
  end
  local function gap() lines[#lines + 1] = "" end
  menu.rows = {}
  -- The title, in the middle, with the one key worth knowing before the rest.
  local title, hint = " marimo ", ("  press %s for %s"):format(shortcuts.help.key, menu.help and "the notebooks" or "help")
  gap()
  put(math.max(0, math.floor((width - #title - #hint) / 2)), { { title, menu.help and "MarimoPickerTitleHelp" or "MarimoPickerTitle" }, { hint, "MarimoPickerDim" } })
  gap()

  if menu.help then
    -- A table, as in mason: what a key does, quietly, then the key.
    local wide = 0
    for _, entry in ipairs(help) do
      wide = math.max(wide, #entry.desc)
    end
    put(GRID.heading, { { "Keyboard shortcuts", "MarimoPickerBold" } })
    for _, entry in ipairs(help) do
      put(GRID.heading, { { entry.desc .. (" "):rep(wide - #entry.desc + GRID.gutter), "MarimoPickerDim" }, { entry.key, "MarimoPickerKey" } })
    end
    gap()
    put(GRID.heading, { { "Markers", "MarimoPickerBold" } })
    put(GRID.heading, { { "●", "MarimoPickerReady" }, { " kernel ready" .. (" "):rep(GRID.gutter), "MarimoPickerDim" }, { "○", "MarimoPickerDim" }, { " no kernel, or one starting or stopping", "MarimoPickerDim" } })
  else
    local named = labels(menu)
    -- A filter on a host that has gone is no filter.
    local only
    for _, host in ipairs(menu.hosts) do
      if host.key == menu.filter then only = host end
    end
    if not menu.loading then menu.filter = only and only.key or nil end

    -- The column: where the second entry starts, for every row. Every
    -- notebook counts, shown or not, so that a filter moves nothing. A name
    -- too long for the grid pushes its own row out, not the column.
    local name_at = GRID.notebook + 2
    local second = name_at + #"changed" + GRID.gutter
    local running, available = {}, {} ---@type marimo.Book[], marimo.Book[]
    for _, book in ipairs(menu.books) do
      local ends = name_at + vim.fn.strdisplaywidth(book.path)
      if ends + GRID.gutter <= GRID.widest then second = math.max(second, ends + GRID.gutter) end
      if not only or book.host.key == only.key then table.insert(live(book) and running or available, book) end
    end
    table.sort(running, before)
    table.sort(available, before)
    --- Spaces that bring text ending at `from` out to the column at `to`.
    local function out(from, to) return (" "):rep(math.max(GRID.gutter, to - from)) end
    local function asked(key, at)
      if not ask or ask.key ~= key then return end
      for index, text in ipairs(ask.lines) do
        put(at, { { text, index == 1 and "MarimoPickerAsk" or "MarimoPickerDim" } })
      end
    end

    -- The filter's line, as mason has it: there with or without a filter,
    -- so that the key is seen. With one it is the only row a host has, so it
    -- is where a host is stopped from.
    if only then
      put(GRID.heading, {
        { "Host Filter: ", "MarimoPickerBold" },
        { named[only.key], "MarimoPickerKey" },
        { (" press %s to clear, %s to stop the host"):format(shortcuts.escape.key, shortcuts.stop.key), "MarimoPickerDim" },
      })
      menu.rows[#lines] = { kind = "host", key = "host/" .. only.key, host = only, col = GRID.heading }
      asked("host/" .. only.key, GRID.heading)
    else
      put(GRID.heading, { { "Host Filter:", "MarimoPickerBold" }, { (" press %s to apply filter"):format(shortcuts.filter.key), "MarimoPickerDim" } })
    end
    gap()

    --- A notebook's row, and under it what is open or asked.
    ---@param book marimo.Book
    local function row(book)
      local item = { kind = "notebook", key = book.host.key .. "/" .. book.id, host = book.host, book = book, col = GRID.notebook }
      local open = menu.expanded == item.key
      local passing = (book.runtime == "starting" or book.runtime == "stopping") and book.runtime or nil
      -- Under a filter every row has the one host, so it is not said again.
      local after = table.concat(vim.tbl_filter(function(part) return part ~= nil end, { not only and named[book.host.key] or nil, passing }), " · ")
      local pieces = {
        { book.runtime == "ready" and "●" or "○", book.runtime == "ready" and "MarimoPickerReady" or "MarimoPickerDim" },
        { " " .. book.path, open and "MarimoPickerBold" or nil },
      }
      if after ~= "" then pieces[#pieces + 1] = { out(name_at + vim.fn.strdisplaywidth(book.path), second) .. after, "MarimoPickerDim" } end
      put(GRID.notebook, pieces)
      menu.rows[#lines] = item
      -- An open notebook: what is known of it, its names under the notebook's
      -- name and its values in the second column.
      if open then
        local kernel = { live(book) and book.runtime or "none" }
        if live(book) and book.kernel then
          if book.kernel.version then kernel[#kernel + 1] = "marimo " .. book.kernel.version end
          if when(book.kernel.created_at) then kernel[#kernel + 1] = "since " .. when(book.kernel.created_at) end
        end
        local known = {
          { "file", book.file and vim.fn.fnamemodify(book.file, ":~") or book.path },
          { "kernel", table.concat(kernel, " · "), live(book) and "MarimoPickerBold" or "MarimoPickerDim" },
          { "host", identity(book.host) },
        }
        if when(book.modified_at) then known[#known + 1] = { "changed", when(book.modified_at) } end
        for _, fact in ipairs(known) do
          put(name_at, { { fact[1] .. out(name_at + #fact[1], second), "MarimoPickerDim" }, { fact[2], fact[3] or "MarimoPickerBold" } })
        end
        local actions = live(book) and { "edit", "stop", "restart" } or { "edit", "start" }
        local hints = {}
        for index, action in ipairs(actions) do
          vim.list_extend(hints, { { shortcuts[action].key, "MarimoPickerKey" }, { " " .. action .. (index < #actions and (" "):rep(GRID.gutter) or ""), "MarimoPickerDim" } })
        end
        put(name_at, hints)
      end
      asked(item.key, name_at)
    end

    put(GRID.heading, { { "Running", "MarimoPickerHeading" }, { (" (%d)"):format(#running), "MarimoPickerDim" } })
    vim.iter(running):each(row)
    gap()
    put(GRID.heading, { { "Available", "MarimoPickerHeading" }, { (" (%d)"):format(#available), "MarimoPickerDim" } })
    vim.iter(available):each(row)
    if menu.loading then
      gap()
      put(GRID.heading, { { "Looking for hosts…", "MarimoPickerDim" } })
    elseif #menu.hosts == 0 then
      gap()
      put(GRID.heading, { { "No hosts are running. :MarimoEdit starts one for the current file.", "MarimoPickerDim" } })
    end
    for _, err in ipairs(menu.loading and {} or menu.errors) do
      put(GRID.heading, { { err, "MarimoPickerDim" } })
    end
  end

  vim.bo[menu.buf].modifiable = true
  api.nvim_buf_set_lines(menu.buf, 0, -1, false, lines)
  vim.bo[menu.buf].modifiable = false
  api.nvim_buf_clear_namespace(menu.buf, ns, 0, -1)
  for priority, mark in ipairs(marks) do
    api.nvim_buf_set_extmark(menu.buf, ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4], priority = 100 + priority })
  end
  if not api.nvim_win_is_valid(menu.win) then return end
  -- The cursor stays with the row it was on, wherever that row now is.
  local at = row_lines(menu)
  local to = at[1]
  if to and menu.rows[to].kind == "host" and at[2] then to = at[2] end -- a notebook, before the filter's line
  for _, line in ipairs(at) do
    if menu.rows[line].key == back then to = line end
  end
  if to then
    api.nvim_win_set_cursor(menu.win, { to, menu.rows[to].col })
  else
    api.nvim_win_set_cursor(menu.win, { 1, 0 })
  end
end

---@param menu marimo.ui.Picker
local function close(menu)
  if menu.watch then menu.watch.close() end
  menu.watch = nil
  if api.nvim_win_is_valid(menu.win) then api.nvim_win_close(menu.win, true) end
  if menu.backdrop and api.nvim_win_is_valid(menu.backdrop) then api.nvim_win_close(menu.backdrop, true) end
end

---@param menu marimo.ui.Picker
---@return marimo.ui.PickerRow?
local function current(menu) return menu.rows[api.nvim_win_get_cursor(menu.win)[1]] end

--- Show or hide what is known about the notebook under the cursor.
---@param menu marimo.ui.Picker
local function toggle(menu)
  local row = current(menu)
  if not row or not row.book then return end
  menu.expanded = menu.expanded ~= row.key and row.key or nil
  render(menu)
end

--- Attach to the notebook under the cursor, in the window the menu was opened from.
---@param menu marimo.ui.Picker
local function edit(menu)
  local row = current(menu)
  if not row or not row.book then return end
  close(menu)
  require("marimo").attach(row.book)
end

--- Narrow the lists to one host, chosen with the user's own picker. Every
--- host is offered, with or without notebooks, since this is also the way
--- to a host that is to be stopped.
---@param menu marimo.ui.Picker
local function filter(menu)
  if #menu.hosts == 0 then return effects.notify("No hosts are running") end
  local named, count = labels(menu), {}
  for _, book in ipairs(menu.books) do
    count[book.host.key] = (count[book.host.key] or 0) + 1
  end
  local hosts = vim.list_slice(menu.hosts)
  table.sort(hosts, function(a, b) return named[a.key] .. a.key < named[b.key] .. b.key end)
  -- A picker in a window of its own takes the focus; the menu stays for it.
  menu.picking = true
  vim.ui.select(hosts, {
    prompt = "Host filter",
    format_item = function(host)
      local notebooks = (count[host.key] or 0) == 1 and "1 notebook" or (count[host.key] or 0) .. " notebooks"
      return ("%s  ·  %s  ·  %s"):format(named[host.key], identity(host), notebooks)
    end,
  }, function(host)
    menu.picking = false
    if not api.nvim_win_is_valid(menu.win) then return end
    api.nvim_set_current_win(menu.win)
    if not host then return end
    menu.filter, menu.left = host.key, nil
    -- The cursor starts again, on the first notebook of what is left.
    api.nvim_win_set_cursor(menu.win, { 1, 0 })
    render(menu)
  end)
end

--- Ask under the row, and wait for the answer. Nothing brings a kernel
--- back, so whatever loses one asks first. The hosts go on being followed
--- while the question stands, so it is kept through every redraw.
---@param menu marimo.ui.Picker
---@param row marimo.ui.PickerRow
---@param question string
---@param verb string What `y` does.
---@param which? string What exactly is meant, when the row does not say.
---@return boolean yes
local function confirmed(menu, row, question, verb, which)
  local lines = { question }
  if which then lines[#lines + 1] = which end
  lines[#lines + 1] = ("y %s   n keep"):format(verb)
  menu.ask = { key = row.key, lines = lines }
  render(menu)
  vim.cmd.redraw()
  local ok, key = pcall(vim.fn.getcharstr)
  menu.ask = nil
  if not (ok and key == "y") then render(menu) end
  return ok and key == "y"
end

--- Ask a host to do something to a notebook's kernel. What comes of it is
--- shown as the host reports it, on the stream the menu follows.
---@param menu marimo.ui.Picker
---@param row marimo.ui.PickerRow
---@param op "runtime.start"|"runtime.stop"|"runtime.restart"
---@param body? table
local function kernel(menu, row, op, body)
  local book = row.book
  if not book then return end
  if not vim.tbl_contains(book.operations or {}, op) then return effects.notify("Host has not granted " .. op) end
  client.request(row.host, { op = op, params = { notebook_id = book.id }, body = body, timeout_ms = 120000 }, function(result)
    if not result.ok then
      local choice = result.problem and result.problem.decisions and result.problem.decisions[1]
      local why = choice and "the host needs a choice first; open the notebook and run a cell" or result.message or "the host refused"
      effects.notify(("%s: %s"):format(book.path, why), "error")
    end
    render(menu)
  end)
end

--- Stop what is under the cursor: one notebook's kernel, or from the
--- filter's line the host, with everything it serves.
---@param menu marimo.ui.Picker
local function stop(menu)
  local row = current(menu)
  if not row then return end
  if row.kind == "host" then
    local what, kernels = identity(row.host), 0
    for _, book in ipairs(menu.books) do
      if book.host.key == row.host.key and live(book) then kernels = kernels + 1 end
    end
    local loss = kernels == 0 and "" or kernels == 1 and " Its kernel will be lost." or (" Its %d kernels will be lost."):format(kernels)
    local which = row.host.process and ("%s · pid %d"):format(what, row.host.process.pid) or what
    if not confirmed(menu, row, "Stop this host?" .. loss, "stop", which) then return end
    menu.ask = { key = row.key, lines = { "Stopping…" } }
    render(menu)
    return discovery.stop(row.host, function(stopped, reason)
      if not stopped then
        effects.notify(("Could not stop the host %s: %s"):format(what, reason or "unknown"), "error")
      elseif not api.nvim_win_is_valid(menu.win) then
        effects.notify("Stopped the host " .. what)
      end
      menu.ask = nil
      if menu.watch then menu.watch.refresh() end
      render(menu)
    end)
  end
  if not row.book or not live(row.book) then return effects.notify(("%s stops a running kernel. %s then %s stops a host."):format(shortcuts.stop.key, shortcuts.filter.key, shortcuts.stop.key)) end
  if confirmed(menu, row, "Stop this kernel? What it holds in memory will be lost.", "stop") then
    kernel(menu, row, "runtime.stop")
  end
end

--- Start a kernel for the notebook under the cursor.
---@param menu marimo.ui.Picker
local function start(menu)
  local row = current(menu)
  if not row or not row.book then return end
  if live(row.book) then return effects.notify(row.book.path .. (" is running. %s restarts it."):format(shortcuts.restart.key)) end
  local decisions = config.options.decisions
  kernel(menu, row, "runtime.start", next(decisions) and { decisions = decisions } or vim.empty_dict())
end

--- Replace the kernel of the notebook under the cursor with a new one.
---@param menu marimo.ui.Picker
local function restart(menu)
  local row = current(menu)
  if not row or not row.book then return end
  if not live(row.book) then return effects.notify(row.book.path .. (" is not running. %s starts it."):format(shortcuts.start.key)) end
  if confirmed(menu, row, "Restart this kernel? What it holds in memory will be lost.", "restart") then
    kernel(menu, row, "runtime.restart")
  end
end

--- Show the menu.
---@return marimo.ui.Picker
function M.open()
  highlights()
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "marimo-picker"
  local menu = { buf = buf, books = {}, hosts = {}, errors = {}, rows = {}, loading = true, help = false }
  -- The editor behind is dimmed, so the menu reads as the one thing in front.
  if M.backdrop < 100 and vim.o.termguicolors then
    local behind = api.nvim_create_buf(false, true)
    vim.bo[behind].bufhidden = "wipe"
    menu.backdrop = api.nvim_open_win(behind, false, {
      relative = "editor",
      width = vim.o.columns,
      height = vim.o.lines,
      row = 0,
      col = 0,
      style = "minimal",
      focusable = false,
      border = "none",
      zindex = 44,
    })
    vim.wo[menu.backdrop].winhighlight = "Normal:MarimoPickerBackdrop"
    vim.wo[menu.backdrop].winblend = M.backdrop
  end
  -- No border of its own: the window takes the user's 'winborder'.
  menu.win = api.nvim_open_win(buf, true, vim.tbl_extend("force", geometry(), { style = "minimal", zindex = 45 }))
  vim.wo[menu.win].cursorline = true
  vim.wo[menu.win].wrap = false

  local function bind(shortcut, action, alias)
    vim.keymap.set("n", alias or shortcut.key, function() action(menu) end, { buffer = buf, nowait = true, desc = shortcut.desc })
  end
  bind(shortcuts.details, toggle)
  bind(shortcuts.edit, edit)
  bind(shortcuts.filter, filter)
  bind(shortcuts.stop, stop)
  bind(shortcuts.start, start)
  bind(shortcuts.restart, restart)
  bind(shortcuts.refresh, function()
    if menu.watch then menu.watch.refresh() end
  end)
  local function toggle_help()
    menu.help = not menu.help
    render(menu)
  end
  bind(shortcuts.help, toggle_help)
  bind(shortcuts.help, toggle_help, "g?")
  bind(shortcuts.close, close)
  bind(shortcuts.escape, function() -- out of the filter first, then out of the menu
    if not menu.filter then return close(menu) end
    menu.filter = nil
    render(menu)
  end)
  -- The cursor moves from row to row, over the headings, the gaps, and what is open under a row.
  local function line() return api.nvim_win_get_cursor(menu.win)[1] end
  local function go(to)
    if to then api.nvim_win_set_cursor(menu.win, { to, menu.rows[to].col }) end
  end
  --- The row `count` rows on from the cursor, stopping at the ends.
  local function step(count)
    local at, here = row_lines(menu), line()
    local index = 1
    for i, row in ipairs(at) do
      if row <= here then index = i end
    end
    go(at[math.max(1, math.min(#at, index + count))])
  end
  local function map(key, action) vim.keymap.set("n", key, action, { buffer = buf, nowait = true }) end
  for _, key in ipairs({ "j", "<Down>", "<C-n>" }) do
    map(key, function() step(vim.v.count1) end)
  end
  for _, key in ipairs({ "k", "<Up>", "<C-p>" }) do
    map(key, function() step(-vim.v.count1) end)
  end
  map("gg", function() go(row_lines(menu)[1]) end)
  map("G", function() local at = row_lines(menu) go(at[#at]) end)
  api.nvim_create_autocmd("CursorMoved", { -- the mouse, a search: settle on the nearest row at or above
    buffer = buf,
    callback = function()
      if next(menu.rows) and not menu.rows[line()] then step(0) end
    end,
  })
  api.nvim_create_autocmd("VimResized", {
    buffer = buf,
    callback = function()
      if not api.nvim_win_is_valid(menu.win) then return end
      api.nvim_win_set_config(menu.win, geometry())
      if menu.backdrop and api.nvim_win_is_valid(menu.backdrop) then
        api.nvim_win_set_config(menu.backdrop, { relative = "editor", row = 0, col = 0, width = vim.o.columns, height = vim.o.lines })
      end
      render(menu)
    end,
  })
  api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        if not menu.picking and api.nvim_get_current_win() ~= menu.win then close(menu) end
      end)
    end,
  })
  api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = function() vim.schedule(function() close(menu) end) end })
  render(menu)
  -- The hosts are followed for as long as the menu is open: what they say is shown as they say it.
  menu.watch = discovery.watch(function(books, errors, hosts)
    menu.books, menu.errors, menu.hosts, menu.loading = books, errors, hosts, false
    render(menu)
  end)
  return menu
end

return M
