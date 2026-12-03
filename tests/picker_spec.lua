-- The :Marimo menu, with the hosts made up.
local t = require("helpers")
local discovery = require("marimo.discovery")
local picker = require("marimo.ui.picker")

local client = require("marimo.protocol.client")

local api = vim.api

local function keys(input) api.nvim_feedkeys(api.nvim_replace_termcodes(input, true, false, true), "mx", false) end

local function host(name, port, pid, called)
  return {
    key = name .. ".json",
    name = called or "marimo",
    url = ("http://127.0.0.1:%d/"):format(port),
    token = "",
    process = { pid = pid, started_at = "" },
    projects = { { id = "dir", name = name, root = "/work/" .. name }, { id = "Open notebooks", name = "Open notebooks" } },
  }
end
local one, two, big = host("one", 2718, 11), host("two", 2719, 22), host("big", 2720, 33, "VS Code")

--- A notebook in its host's directory project, or in a named project that has no directory.
---@return marimo.Book
local function book(host, path, runtime, modified_at, project)
  local name = host.key:gsub("%.json$", "")
  return {
    host = host,
    id = path,
    name = path,
    path = path,
    project = project or name,
    project_id = project or "dir",
    root = not project and "/work/" .. name or nil,
    file = not project and ("/work/%s/%s"):format(name, path) or nil,
    runtime = runtime,
    modified_at = modified_at,
    operations = { "runtime.start", "runtime.stop", "runtime.restart" },
  }
end

--- Open the menu over made-up hosts. Returns it, and the hosts that were stopped.
local function open(books, hosts)
  local stopped = {}
  discovery.watch = function(on_change)
    local function report() on_change(vim.deepcopy(books), {}, hosts) end
    report()
    return { refresh = report, close = function() end }
  end
  discovery.stop = function(stopping, callback)
    stopped[#stopped + 1] = stopping.key
    books = vim.tbl_filter(function(b) return b.host.key ~= stopping.key end, books)
    hosts = vim.tbl_filter(function(h) return h.key ~= stopping.key end, hosts)
    callback(true)
  end
  vim.cmd("silent! only")
  return picker.open(), stopped
end

--- Choose the nth host that `<C-f>` offers. Returns what was offered.
local function choosing(nth, act)
  local select, offered = vim.ui.select, nil
  vim.ui.select = function(items, opts, choose)
    offered = vim.tbl_map(opts.format_item, items)
    choose(items[nth])
  end
  act()
  vim.ui.select = select
  return offered
end

--- The menu below its title, without the spaces that end a line, and
--- without the line that says there is no filter.
local function rows(menu)
  local lines = api.nvim_buf_get_lines(menu.buf, 0, -1, false)
  local below = vim.tbl_map(function(line) return (line:gsub("%s+$", "")) end, vim.list_slice(lines, 4))
  if below[1] == "  Host Filter: press <C-f> to apply filter" then return vim.list_slice(below, 3) end
  return below
end

--- A host serving a directory: two notebooks with a kernel, three without,
--- and one more notebook opened from outside the directory.
local function directory()
  return {
    book(big, "loose.py", "offline", nil, "Open notebooks"),
    book(big, "old.py", "offline", "2026-01-01T00:00:00Z"),
    book(big, "q3.py", "ready", "2026-03-01T00:00:00Z"),
    book(big, "new.py", "offline", "2026-06-01T00:00:00Z"),
    book(big, "churn.py", "starting", "2026-02-01T00:00:00Z"),
    book(big, "ended.py", "ended", "2026-04-01T00:00:00Z"),
  }
end

--- The requests the menu makes while `act` runs, each answered at once.
local function requests(act, answer)
  local real, made = client.request, {}
  client.request = function(host, spec, callback)
    made[#made + 1] = { host.key, spec.op, spec.params.notebook_id }
    callback(answer or { ok = true, status = 202, data = {} })
  end
  act()
  client.request = real
  return made
end

local function attaching(act)
  local marimo, attached = require("marimo"), nil
  local real = marimo.attach
  marimo.attach = function(chosen) attached = chosen.path end
  act()
  marimo.attach = real
  return attached
end

return {
  ["the menu has a title, the notebooks with a kernel, then the rest, each under a heading with a count"] = function()
    local menu = open(vim.list_extend({ book(one, "a.py", "ready"), book(two, "idle.py", "offline") }, directory()), { one, two, big })
    local lines = api.nvim_buf_get_lines(menu.buf, 0, -1, false)
    t.eq({ "", "marimo   press ? for help", "", "  Host Filter: press <C-f> to apply filter", "" }, { lines[1], vim.trim(lines[2]), lines[3], lines[4], lines[5] })
    t.eq({
      "  Running (3)",
      "    ● q3.py      big",
      "    ○ churn.py   big · starting",
      "    ● a.py       one",
      "",
      "  Available (5)",
      "    ○ new.py     big",
      "    ○ ended.py   big",
      "    ○ old.py     big",
      "    ○ idle.py    two",
      "    ○ loose.py   big",
    }, rows(menu), "every host's, the latest changed first, each with its host's directory in one column")
    t.eq(7, api.nvim_win_get_cursor(menu.win)[1], "the cursor starts on the first notebook")
    keys("jjj")
    t.eq(12, api.nvim_win_get_cursor(menu.win)[1], "j steps over the gap and the heading")
    keys("99j")
    t.eq(16, api.nvim_win_get_cursor(menu.win)[1], "and stops at the last row")
    keys("gg")
    t.eq(7, api.nvim_win_get_cursor(menu.win)[1])
    keys("q")
    t.eq(false, api.nvim_win_is_valid(menu.win))
  end,

  ["the window keeps its size and place whatever it shows"] = function()
    local menu = open(directory(), { big })
    local function place() local at = api.nvim_win_get_config(menu.win) return { at.width, at.height, at.row, at.col } end
    local before = place()
    keys("<CR>") -- a notebook's details
    keys("X") -- a question, answered with n
    keys("n")
    choosing(1, function() keys("<C-f>") end)
    keys("?")
    t.eq(before, place())
    keys("q")
  end,

  ["Enter on a notebook shows what is known about it, one notebook at a time"] = function()
    local menu = open(directory(), { big })
    keys("<CR>")
    t.eq({
      "  Running (2)",
      "    ● q3.py      big",
      "      file       /work/big/q3.py",
      "      kernel     ready",
      "      host       VS Code :2720",
      "      changed    2026-03-01 00:00 UTC",
      "      e edit   X stop   R restart",
      "    ○ churn.py   big · starting",
    }, vim.list_slice(rows(menu), 1, 8), "the values are in the second column too")
    t.eq("    ● q3.py      big", api.nvim_get_current_line(), "the cursor stays on the notebook")
    keys("j") -- over the details, to the next notebook
    t.eq("    ○ churn.py   big · starting", api.nvim_get_current_line())
    keys("<CR>")
    t.eq({ "    ● q3.py      big", "    ○ churn.py   big · starting", "      file       /work/big/churn.py" }, vim.list_slice(rows(menu), 2, 4), "the other one closes")
    keys("<CR>")
    t.eq(9, #rows(menu), "and Enter again closes this one")
    keys("G<CR>") -- a notebook with no kernel, and no file the host can name
    t.eq({ "    ○ loose.py   big", "      file       loose.py", "      kernel     none", "      host       VS Code :2720", "      e edit   s start" }, vim.list_slice(rows(menu), 9))
    keys("q")
  end,

  ["Ctrl-F narrows both lists to one host, on a line that says so, and Esc clears it before it closes"] = function()
    local menu = open(vim.list_extend({ book(one, "a.py", "ready"), book(two, "idle.py", "offline") }, directory()), { one, two, big })
    local offered = choosing(1, function() keys("<C-f>") end)
    t.eq({ "big  ·  VS Code :2720  ·  6 notebooks", "one  ·  marimo :2718  ·  1 notebook", "two  ·  marimo :2719  ·  1 notebook" }, offered, "every host is offered")
    t.eq({
      "  Host Filter: big press <Esc> to clear, X to stop the host",
      "",
      "  Running (2)",
      "    ● q3.py",
      "    ○ churn.py   starting",
      "",
      "  Available (4)",
      "    ○ new.py",
      "    ○ ended.py",
      "    ○ old.py",
      "    ○ loose.py",
    }, rows(menu), "the host is said once, and the column has not moved")
    t.eq("    ● q3.py", api.nvim_get_current_line(), "the cursor is on a notebook, not on the filter's line")
    keys("<Esc>")
    t.eq({ true, "  Running (3)" }, { api.nvim_win_is_valid(menu.win), rows(menu)[1] })
    keys("<Esc>")
    t.eq(false, api.nvim_win_is_valid(menu.win))
  end,

  ["a picker that takes the focus does not close the menu, and choosing nothing leaves it as it was"] = function()
    local menu = open(directory(), { big })
    local select = vim.ui.select
    vim.ui.select = function(_, _, choose)
      vim.cmd("new") -- a picker in a window of its own
      vim.wait(20, function() return false end)
      vim.cmd("bwipeout")
      choose(nil)
    end
    keys("<C-f>")
    vim.ui.select = select
    vim.wait(20, function() return false end)
    t.eq({ true, menu.win, "  Running (2)" }, { api.nvim_win_is_valid(menu.win), api.nvim_get_current_win(), rows(menu)[1] })
    keys("q")
  end,

  ["two hosts serving one directory are told apart by port, and a long name does not move the column"] = function()
    local twin = host("one", 2719, 22)
    twin.key = "twin.json"
    local long = ("deep/"):rep(9) .. "x.py"
    local far = book(twin, long, "ready")
    far.root, far.project = "/work/one", "one"
    local menu = open({ book(one, "a.py", "ready"), far }, { one, twin })
    t.eq({
      "  Running (2)",
      "    ● a.py      one :2718",
      "    ● " .. long .. "   one :2719",
      "",
      "  Available (0)",
    }, rows(menu))
    keys("q")
  end,

  ["? shows the keys in place of the list, and ? again brings the list back"] = function()
    local menu = open(directory(), { big })
    keys("j?")
    local shown = rows(menu)
    t.eq({
      "  Keyboard shortcuts",
      "  Toggle help                       ?",
      "  Toggle notebook details           <CR>",
      "  Edit notebook                     e",
      "  Start kernel                      s",
      "  Stop kernel                       X",
      "  Restart kernel                    R",
      "  Apply host filter                 <C-f>",
      "  Clear host filter                 <Esc>",
      "  Stop host, on the filter's line   X",
      "  Look for hosts again              r",
      "  Close window                      q",
      "  Close window                      <Esc>",
      "",
      "  Markers",
      "  ● kernel ready   ○ no kernel, or one starting or stopping",
    }, shown, "what a key does, then the key, as mason has it, and nothing more")
    local widest = 0
    for _, line in ipairs(shown) do
      widest = math.max(widest, vim.fn.strdisplaywidth(line))
    end
    t.eq({ true, "marimo   press ? for the notebooks" }, { widest <= 60, vim.trim(api.nvim_buf_get_lines(menu.buf, 1, 2, false)[1]) }, "it fits a window in an 80-column terminal")
    keys("?")
    t.eq({ "  Running (2)", "    ○ churn.py   big · starting" }, { rows(menu)[1], api.nvim_get_current_line() }, "with the cursor where it was")
    keys("q")
  end,

  ["with nothing running, and with no hosts, the menu says so"] = function()
    local menu = open({ book(one, "a.py", "offline") }, { one })
    t.eq({ "  Running (0)", "", "  Available (1)", "    ○ a.py      one" }, rows(menu))
    keys("q")
    menu = open({}, {})
    t.eq({ "  Running (0)", "", "  Available (0)", "", "  No hosts are running. :MarimoEdit starts one for the current file." }, rows(menu))
    keys("q")
  end,

  ["/ searches the list as it does any buffer"] = function()
    local menu = open(directory(), { big })
    keys("/ended<CR>")
    t.eq({ true, "    ○ ended.py   big" }, { api.nvim_win_is_valid(menu.win), api.nvim_get_current_line() })
    keys("q")
  end,

  ["e edits a notebook here, whichever list it is in"] = function()
    local menu = open(vim.list_extend({ book(one, "a.py", "ready") }, directory()), { one, big })
    t.eq({ "churn.py", false }, { attaching(function() keys("je") end), api.nvim_win_is_valid(menu.win) })
    menu = picker.open()
    t.eq("old.py", attaching(function() keys("Gke") end))
  end,

  ["X on the filter's line stops the host, after asking under it, and the filter goes with the host"] = function()
    local menu, stopped = open(vim.list_extend({ book(one, "a.py", "ready") }, directory()), { one, big })
    choosing(1, function() keys("<C-f>") end)
    keys("k") -- from the first notebook up to the filter's line
    local asked
    local real = vim.fn.getcharstr
    vim.fn.getcharstr = function()
      asked = vim.list_slice(rows(menu), 1, 4)
      return "n"
    end
    keys("X")
    vim.fn.getcharstr = real
    t.eq({ "  Host Filter: big press <Esc> to clear, X to stop the host", "  Stop this host? Its 2 kernels will be lost.", "  VS Code :2720 · pid 33", "  y stop   n keep" }, asked, "the question says which host")
    t.eq({ {}, "" }, { stopped, rows(menu)[2] }, "any key but y keeps it, and the question goes")
    keys("Xy")
    t.eq({ "big.json" }, stopped)
    t.eq({ "  Running (1)", "    ● a.py      one", "", "  Available (0)" }, rows(menu), "what is left is every other host's")
    keys("q")
  end,

  ["what the hosts say while a question stands is shown, and the question stays"] = function()
    local books = { book(one, "a.py", "ready") }
    local report
    discovery.watch = function(on_change)
      report = function() on_change(vim.deepcopy(books), {}, { one }) end
      report()
      return { refresh = report, close = function() end }
    end
    local menu = picker.open()
    local during
    local real = vim.fn.getcharstr
    vim.fn.getcharstr = function()
      books[2] = book(one, "b.py", "ready") -- another client starts a kernel
      report()
      during = vim.list_slice(rows(menu), 1, 5)
      return "n"
    end
    requests(function() keys("X") end)
    vim.fn.getcharstr = real
    t.eq({ "  Running (2)", "    ● a.py      one", "      Stop this kernel? What it holds in memory will be lost.", "      y stop   n keep", "    ● b.py      one" }, during)
    t.eq({ "  Running (2)", "    ● a.py      one", "    ● b.py      one" }, vim.list_slice(rows(menu), 1, 3), "and goes once it is answered")
    keys("q")
  end,

  ["a notebook keeps the cursor when its kernel starts and it changes lists"] = function()
    local books = { book(one, "a.py", "ready"), book(one, "b.py", "offline"), book(one, "c.py", "offline") }
    local report
    discovery.watch = function(on_change)
      report = function() on_change(vim.deepcopy(books), {}, { one }) end
      report()
      return { refresh = report, close = function() end }
    end
    local menu = picker.open()
    keys("G")
    t.eq("    ○ c.py      one", api.nvim_get_current_line())
    books[3] = book(one, "c.py", "ready")
    report()
    t.eq({ "    ● c.py      one", "  Running (2)" }, { api.nvim_get_current_line(), rows(menu)[1] })
    keys("q")
  end,

  ["X on a running notebook stops its kernel, after asking, and does nothing to one that is not running"] = function()
    local menu, stopped = open(vim.list_extend({ book(one, "a.py", "ready") }, directory()), { one, big })
    t.eq({}, requests(function() keys("Xn") end), "any key but y keeps it")
    t.eq({ { "big.json", "runtime.stop", "q3.py" } }, requests(function() keys("Xy") end))
    local notify, said = vim.notify, 0
    vim.notify = function() said = said + 1 end
    local made = requests(function() keys("GX") end) -- a notebook with no kernel
    vim.notify = notify
    t.eq({ {}, 1, {} }, { made, said, stopped })
    keys("q")
  end,

  ["s starts a kernel for a notebook without one, and R restarts one after asking"] = function()
    local menu = open(directory(), { big })
    t.eq({ { "big.json", "runtime.start", "old.py" } }, requests(function() keys("Gks") end))
    t.eq({}, requests(function() keys("ggRn") end))
    t.eq({ { "big.json", "runtime.restart", "q3.py" } }, requests(function() keys("Ry") end))
    local notify, said = vim.notify, 0
    vim.notify = function() said = said + 1 end
    local made = requests(function()
      keys("s") -- already running
      keys("GR") -- not running
    end)
    t.eq({ {}, 2 }, { made, said }, "each says what the other key is for")
    said = 0
    requests(function() keys("Gs") end, { ok = false, status = 409, problem = { decisions = { { id = "env" } } } })
    vim.notify = notify
    t.eq(1, said, "a start the host cannot make by itself is reported")
    keys("q")
  end,
}
