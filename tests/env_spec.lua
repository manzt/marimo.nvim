local t = require("helpers")
local api = vim.api
local environment = require("marimo.env")
local host = require("marimo.env.host")
local Msg = require("marimo.app.msg")
local function ready()
  local model = t.live()
  model.ops["runtime.execute"] = true
  model.records.runtime.kernel = { id = "kernel", state = { status = "ready" } }
  return model
end

-- Panel tests supply the host's replies. The event-stream test drives the
-- notebook loop with the protocol client replaced.
local function panel(label, check)
  return function()
    local nb = { uri = "marimo://test/" .. label, program = { model = ready() } }
    local request, requests = host.request, {}
    host.request = function(_, payload) requests[#requests + 1] = payload end
    local ok, err = xpcall(function()
      environment.open(nb)
      check(nb.env, requests)
    end, debug.traceback)
    host.request = request
    if nb.env then
      nb.env:dispose()
      vim.wait(100, function() return not nb.env end)
    end
    assert(ok, err)
  end
end

local function keys(input) vim.api.nvim_feedkeys(vim.keycode(input), "mxt", false) end

local function heading(env)
  local ns = vim.api.nvim_get_namespaces()["marimo.env.header"]
  local mark = vim.api.nvim_buf_get_extmark_by_id(env.buffers[env.mode], ns, 1, { details = true })
  for _, row in ipairs(mark[3].virt_lines) do
    if row[1] and row[1][2] == "MarimoPickerHeading" then
      return vim.trim(table.concat(vim.tbl_map(function(chunk) return chunk[1] end, row)))
    end
  end
end

return {
  ["reopening the environment shows the heading before and after the host refresh"] = panel("env-reopen", function(env)
    local rows = {}
    for i = 1, 60 do rows[i] = "package" .. i end
    local snapshot = { backend = "uv", rows = rows, roots = {}, nodes = {}, manifest = "" }
    env:receive({ snapshot = snapshot })
    keys("39Gq")
    environment.open(env.nb)
    local function check_heading()
      vim.cmd.redraw()
      local view = vim.fn.winsaveview()
      t.eq({ 1, 1, env.header_height }, { view.lnum, view.topline, view.topfill })
    end
    check_heading()
    local refreshed = vim.deepcopy(snapshot)
    table.insert(refreshed.rows, table.remove(refreshed.rows, 1))
    env:receive({ snapshot = refreshed })
    check_heading()
  end),

  ["S to sync follows the editable draft across packages, manifest and review"] = panel("env-staged", function(env)
    local snapshot = {
      rows = { "click", "marimo" }, roots = { "click==1" }, nodes = { ["click==1"] = { "child==2" } },
      manifest = 'dependencies = ["click", "marimo"]', backend = "uv",
    }
    env:receive({ snapshot = snapshot })
    t.eq(snapshot.rows, api.nvim_buf_get_lines(env.buffers.rows, 0, -1, false))
    t.eq(env.header_height, api.nvim_win_call(env.win, vim.fn.winsaveview).topfill, "the heading is visible above the editable rows")
    keys("<CR>")
    local function signs(row)
      return api.nvim_eval_statusline(vim.wo.statuscolumn, { winid = env.win, use_statuscol_lnum = row }).str
    end
    local clean_branch = signs(1)
    assert(clean_branch:find("▾", 1, true))
    t.eq("Packages:", heading(env))
    local function edit(sequence)
      keys(sequence)
      api.nvim_exec_autocmds("TextChanged", { buffer = api.nvim_get_current_buf() })
    end
    edit("U")
    t.eq("Packages:  S to sync", heading(env))
    t.eq("  ▏ ▾ ", signs(1), "staging preserves the expanded disclosure")
    assert(not signs(2):find("▏", 1, true), "generated children stay clean")
    keys("<Tab>")
    env:receive({ manifest = snapshot.manifest, actions = { click = "upgrade" } })
    t.eq("Changes:  S to sync", heading(env))
    keys("M")
    env:receive({ manifest = snapshot.manifest, actions = { click = "upgrade" } })
    t.eq("Manifest:  S to sync", heading(env), "an upgrade can leave the preview TOML identical")
    keys("q")
    edit("U")
    t.eq("Packages:", heading(env))
    t.eq(clean_branch, signs(1))
    edit("dd")
    t.eq("Packages:  S to sync", heading(env))
    edit("u")
    t.eq("Packages:", heading(env))
    keys("M")
    env:receive({ manifest = snapshot.manifest })
    edit("I# <Esc>")
    t.eq("Manifest:  S to sync", heading(env))
    t.eq("▏", vim.trim(signs(1)))
    edit("u")
    t.eq("Manifest:", heading(env))
    keys("q")
    edit("Gopackaging<Esc>")
    t.eq("Packages:  S to sync", heading(env))
    t.eq("▏", vim.trim(signs(4)))
    keys("S")
    env:receive({ error = "Could not sync", snapshot = snapshot, actions = {} })
    t.eq("Packages:  S to sync  Could not sync", heading(env), "a saved manifest can still need a sync")
    keys("S")
    env:receive({ snapshot = snapshot })
    t.eq("Packages:  Environment synced", heading(env))
    t.eq(clean_branch, signs(1))
  end),

  ["staged bars keep their diff colors while the note follows only the cursor"] = panel("env-note", function(env)
    local snapshot = { backend = "uv", nodes = {}, roots = { "httpx==0.28.1" }, rows = { "marimo", "httpx>=0.27" }, manifest = "" }
    env:receive({ snapshot = snapshot })
    local buf = env.buffers.rows
    local ns = api.nvim_get_namespaces()["marimo.env"]
    local function drawn(i)
      local detail, sign
      for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, ns, { i - 1, 0 }, { i - 1, -1 }, { details = true })) do
        local d = mark[4]
        if d.virt_text then detail = d.virt_text end
        if d.sign_text and vim.trim(d.sign_text) == "▏" then sign = d.sign_hl_group end
      end
      return { detail, sign }
    end
    local add = vim.fn.hlexists("GitSignsAdd") == 1 and "GitSignsAdd" or "Added"
    local change = vim.fn.hlexists("GitSignsChange") == 1 and "GitSignsChange" or "Changed"
    local function cursor(i)
      api.nvim_win_set_cursor(env.win, { i, 0 })
      api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
    end
    api.nvim_buf_set_lines(buf, 1, -1, false, { "polars", "httpx>=0.28" })
    api.nvim_exec_autocmds("TextChangedI", { buffer = buf })
    cursor(3)
    t.eq({ { { "0.28.1   was >=0.27", "MarimoPickerDim" } }, change }, drawn(3))
    t.eq({ nil, add }, drawn(2))
    cursor(2)
    t.eq({ { { "new requirement", "MarimoPickerDim" } }, add }, drawn(2))
    t.eq({ { { "0.28.1", "MarimoPickerDim" } }, change }, drawn(3))
    local header = api.nvim_buf_get_extmark_by_id(buf, api.nvim_get_namespaces()["marimo.env.header"], 1, { details = true })
    local section = header[3].virt_lines[#header[3].virt_lines]
    t.eq({ { "  S", "MarimoPickerBold" }, { " to sync", "MarimoPickerDim" } }, vim.list_slice(section, 2))
    cursor(3)
    keys("U")
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    t.eq({ { { "0.28.1   was >=0.27 · upgrade on sync", "MarimoPickerDim" } }, change }, drawn(3))
    keys("S")
    snapshot.rows = { "marimo", "polars>=1", "httpx>=0.28" }
    env:receive({ snapshot = snapshot })
    t.eq({}, drawn(2))
    t.eq({ { { "0.28.1", "MarimoPickerDim" } } }, drawn(3))
  end),

  ["sync follows the selected package and keeps its place on screen"] = panel("env-sync", function(env, sent)
    local rows = { "marimo" }
    for i = 1, 60 do rows[#rows + 1] = "package" .. i end
    local snapshot = { rows = rows, roots = {}, nodes = {}, manifest = "", backend = "uv" }
    env:receive({ snapshot = snapshot })
    local win, buf = env.win, env.buffers.rows
    api.nvim_win_set_cursor(win, { 40, 3 })
    vim.fn.winrestview({ topline = 35 })
    local function footer()
      return table.concat(vim.tbl_map(function(chunk) return chunk[1] end, api.nvim_win_get_config(win).footer))
    end
    keys("U")
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert(footer():find("S to sync", 1, true), "the hint stays visible below the heading")
    keys("U")
    api.nvim_exec_autocmds("TextChanged", { buffer = buf })
    assert(not footer():find("S to sync", 1, true))
    local before = vim.fn.winsaveview()
    local selected = api.nvim_get_current_line()
    local resolved = vim.deepcopy(snapshot)
    table.insert(resolved.rows, 2, table.remove(resolved.rows, 51) .. "==1")
    vim.defer_fn(function() env:receive({ snapshot = resolved }) end, 5)
    vim.cmd.write()
    vim.wait(10)
    local after = vim.fn.winsaveview()
    t.eq({ selected, before.col, before.lnum - before.topline }, {
      api.nvim_get_current_line(), after.col, after.lnum - after.topline,
    }, "a resolver reorder keeps the same package at the same screen offset")
    keys("S")
    t.eq({ 3, "write" }, { #sent, env.busy }, "S starts the sync and returns before the host replies")
    env:progress("Installing click")
    assert(footer():find("Installing click", 1, true))
    keys("Sj")
    t.eq(3, #sent, "a second S cannot submit twice")
    local browsing = vim.fn.winsaveview()
    env:receive({ snapshot = resolved })
    t.eq({ win, buf, browsing }, { api.nvim_get_current_win(), api.nvim_get_current_buf(), vim.fn.winsaveview() })
  end),

  ["sync from the manifest or review leaves that buffer open"] = panel("env-sync-views", function(env)
    local snapshot = { rows = { "marimo" }, roots = {}, nodes = {}, manifest = 'dependencies = ["marimo"]', backend = "uv" }
    env:receive({ snapshot = snapshot })
    local edited = '# comment\n' .. snapshot.manifest
    keys("M")
    env:receive({ manifest = snapshot.manifest })
    api.nvim_buf_set_lines(0, 0, -1, false, vim.split(edited, "\n", { plain = true }))
    api.nvim_win_set_cursor(0, { 2, 5 })
    local place = vim.fn.winsaveview()
    local updated = vim.tbl_extend("force", snapshot, { manifest = edited })
    vim.defer_fn(function() env:receive({ snapshot = updated }) end, 5)
    vim.cmd.write()
    vim.wait(10)
    t.eq({ "manifest", env.buffers.manifest, place, false }, { env.mode, api.nvim_get_current_buf(), vim.fn.winsaveview(), vim.bo.modified })
    keys("q<Tab>")
    env:receive({ manifest = snapshot.manifest })
    local diff = api.nvim_buf_get_lines(0, 0, -1, false)
    keys("S")
    t.eq("write", env.busy)
    env:receive({ snapshot = snapshot })
    t.eq({ "review", env.buffers.review, diff }, { env.mode, api.nvim_get_current_buf(), api.nvim_buf_get_lines(0, 0, -1, false) })
  end),

  ["branches expand inline and never enter the manifest draft"] = panel("env-inline", function(env, sent)
    local snapshot = {
      rows = { "click", "marimo[lsp]" }, roots = { "click==1", "marimo==2" }, backend = "uv",
      manifest = 'dependencies = ["click", "marimo[lsp]"]',
      nodes = { ["marimo==2"] = { "alpha==3", "beta==1" }, ["alpha==3"] = { "marimo==2" } },
    }
    env:receive({ snapshot = snapshot, runtime = "kernel" })
    local buf, win = env.buffers.rows, env.win
    api.nvim_win_set_cursor(win, { 2, 3 })
    keys("<CR>")
    t.eq({ win, buf, { 2, 3 }, false }, { api.nvim_get_current_win(), api.nvim_get_current_buf(), api.nvim_win_get_cursor(win), vim.bo[buf].modified })
    assert(api.nvim_buf_get_lines(buf, 2, 3, false)[1]:find("▸ alpha", 1, true))
    keys("jl")
    assert(api.nvim_buf_get_lines(buf, 3, 4, false)[1]:find("↩", 1, true), "cycle terminates inline")
    keys("lh")
    t.eq(3, api.nvim_win_get_cursor(win)[1])
    keys("?")
    t.eq(win, api.nvim_get_current_win())
    keys("?")
    t.eq(buf, api.nvim_get_current_buf())
    env:request("review")
    t.eq(snapshot.rows, sent[#sent].lines)
    env:receive({ manifest = snapshot.manifest })
    keys("<Tab>")
    api.nvim_buf_set_text(buf, 2, 0, 2, 0, { "edited " })
    local requests = #sent
    local ok, why = pcall(vim.cmd.write)
    assert(not ok and tostring(why):find("Only direct requirements", 1, true))
    t.eq(requests, #sent, "a changed child cannot trigger a sync")
    env:receive({ snapshot = snapshot, runtime = "kernel" })
    api.nvim_win_set_cursor(win, { 2, 0 })
    keys("<CR>")
    t.eq(snapshot.rows, api.nvim_buf_get_lines(buf, 0, -1, false))
  end),

  ["environment help and read-only palettes share the same frame"] = panel("env-frame", function(env)
    env:receive({ snapshot = { backend = "uv", roots = {}, nodes = {}, rows = { "marimo" }, manifest = "" } })
    local function frame(win)
      local config = api.nvim_win_get_config(win)
      return { config.width, config.height, config.row, config.col, config.border }
    end
    local expected = frame(env.win)
    keys("?")
    t.eq("  Keyboard shortcuts", api.nvim_buf_get_lines(0, 0, 1, false)[1])
    t.eq(false, vim.bo.modifiable)
    keys("?q")
    require("marimo.ui.palette").show("Variables", function(add_line) add_line(2, { { "x = 1" } }) end)
    t.eq(expected, frame(api.nvim_get_current_win()))
    keys("q")
  end),

  ["the host adapter rejects unavailable or replaced kernels before sending a draft"] = function()
    local model = ready()
    local message
    local view = { nb = { program = { model = model } }, receive = function(_, answer) message = answer.error end }
    host.request(view, { operation = "write" }, "replaced")
    assert(message:find("kernel changed"))
    model.records.runtime = {}
    host.request(view, { operation = "read" })
    assert(message:find("running kernel"))
    model.ops["runtime.execute"] = nil
    host.request(view, { operation = "read" })
    assert(message:find("runtime.execute", 1, true))
  end,

  ["the panel follows its accepted scratch run on the notebook stream"] = function()
    local client = require("marimo.protocol.client")
    local local_leader = vim.g.maplocalleader
    local request, stream, notify = client.request, client.stream, vim.notify
    local replies, messages = {}, {}
    client.request = function(_, spec, reply)
      if spec.op == "runtime.execute" then replies[#replies + 1] = reply end
    end
    client.stream = function() return { close = function() end } end
    vim.notify = function(text) messages[#messages + 1] = text end
    local program
    local ok, err = xpcall(function()
      vim.g.maplocalleader = ","
      local book = vim.deepcopy(t.book)
      table.insert(book.operations, "runtime.execute")
      program = require("marimo.runtime").start(book, { language_servers = false, on_stop = function() end })
      local function events(...) program:dispatch(Msg.received_events({ ... })) end
      local function execution(id)
        return t.event("execution", { id = id, run_id = id, runtime_id = "kernel", state = { status = "running" } })
      end
      local function output(run, seq, text)
        return t.event("console", { id = run .. seq, execution_id = run, seq = seq, content = { kind = "text", stream = "stdout", text = text } })
      end
      events(t.event("cell", t.cell("a", "x = 1", 1)), t.event("document", t.document({ "a" }, 1)),
        t.event("runtime", { id = "kernel", state = { status = "ready" } }), t.event("ready"))
      program:render()
      t.eq("<Cmd>MarimoEnv<CR>", vim.fn.maparg(",pm", "n"))
      keys("<CR>")
      local cell = api.nvim_get_current_win()
      keys(",pm")
      local env = program.ui.env
      assert(api.nvim_win_get_config(env.win).zindex > api.nvim_win_get_config(cell).zindex)
      local snapshot = { backend = "uv", rows = { "marimo" }, roots = {}, nodes = {}, manifest = "" }
      local result = vim.json.encode({ snapshot = snapshot }) .. "\n"
      events(execution("other"), output("other", 1, 'marimo.nvim/env {"error":"wrong run"}\n'),
        execution("read"), output("read", 2, result), output("read", 1, "marimo.nvim/env "))
      t.eq(nil, env.snapshot)
      replies[1]({ ok = true, data = { id = "read" } })
      t.eq(snapshot, env.snapshot)

      keys("S")
      t.eq("Packages:  Syncing…", heading(env))
      replies[2]({ ok = true, data = { id = "sync" } })
      local progress, reports = env.progress, {}
      env.progress = function(self, message)
        reports[#reports + 1] = message
        progress(self, message)
      end
      events(execution("sync"), output("sync", 1, 'marimo.nvim/env-progress [1,"Installing click"]\n'))
      t.eq("Packages:  Installing click", heading(env))
      events(t.event("run", { id = "sync", state = { status = "completed", outcome = { kind = "succeeded" } } }))
      t.eq("write", env.busy, "the final stdout record can arrive after completion")
      events(output("sync", 2, "marimo.nvim/env " .. result))
      t.eq({ "Installing click" }, reports, "new events do not replay old progress")
      t.eq("Packages:  Environment synced", heading(env))
      t.eq({}, messages)

      keys("S")
      program:dispatch(Msg.lost_connection())
      assert(env.notice:find("Lost contact"))
      events(t.event("ready"))
      keys("Sq")
      replies[3]({ ok = false, message = "late" })
      t.eq("write", env.busy, "a late reply cannot finish the retry")
      replies[4]({ ok = true, data = { id = "retry" } })
      events(execution("retry"), output("retry", 1, "marimo.nvim/env " .. result))
      t.eq({ "marimo: demo.py · Environment synced" }, messages)
    end, debug.traceback)
    if program then program.ui:close() end
    vim.g.maplocalleader = local_leader
    client.request, client.stream, vim.notify = request, stream, notify
    assert(ok, err)
  end,
}
