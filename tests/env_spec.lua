local t = require("helpers")
local app = require("marimo.app.update")
local Msg = require("marimo.app.msg")
local function ready()
  local model = t.live()
  model.ops["runtime.execute"] = true
  model.records.runtime.kernel = { id = "kernel", state = { status = "ready" } }
  return model
end

local function begin(model)
  local commands = app.update(model, Msg.invoked_env({ operation = "read" }))
  t.eq("env_execute", commands[1].type)
  return commands[1].serial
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
  ["S to sync follows the editable draft across packages, manifest and review"] = function()
    local api = vim.api
    local nb = { uri = "marimo://test/env-staged", program = { model = ready(), dispatch = function() end } }
    require("marimo.ui.env").open(nb)
    local env = nb.env
    local snapshot = {
      rows = { "click", "marimo" }, roots = { "click==1" }, nodes = { ["click==1"] = { "child==2" } },
      manifest = 'dependencies = ["click", "marimo"]', backend = "uv",
    }
    env:receive({ snapshot = snapshot })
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
    edit("A>=2<Esc>")
    t.eq("  ▏ ▾ ", signs(1), "editing a version marks the existing requirement")
    assert(not signs(3):find("▏", 1, true))
    edit("u")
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
    env:dispose()
    vim.wait(50, function() return not nb.env end)
  end,

  ["staged bars keep their diff colors while the note follows only the cursor"] = function()
    local api = vim.api
    local nb = { uri = "marimo://test/env-note", program = { model = ready(), dispatch = function() end } }
    require("marimo.ui.env").open(nb)
    local env = nb.env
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
    env:dispose()
    vim.wait(50, function() return not nb.env end)
  end,

  ["sync follows the selected package and keeps its place on screen"] = function()
    local api = vim.api
    local nb = { uri = "marimo://test/env-sync", program = { model = ready() } }
    local writes = 0
    function nb.program:dispatch(msg)
      if msg.payload.operation == "write" then writes = writes + 1 end
    end
    require("marimo.ui.env").open(nb)
    local env = nb.env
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
    t.eq({ 2, "write" }, { writes, env.busy }, "S starts the sync and returns before the host replies")
    env:progress("Installing click")
    assert(footer():find("Installing click", 1, true))
    keys("Sj")
    t.eq(2, writes, "a second S cannot submit twice")
    local browsing = vim.fn.winsaveview()
    env:receive({ snapshot = resolved })
    t.eq({ win, buf, browsing }, { api.nvim_get_current_win(), api.nvim_get_current_buf(), vim.fn.winsaveview() })
    env:dispose()
    vim.wait(50, function() return not nb.env end)
  end,

  ["sync from the manifest or review leaves that buffer open"] = function()
    local api = vim.api
    local nb = { uri = "marimo://test/env-sync-views", program = { model = ready(), dispatch = function() end } }
    require("marimo.ui.env").open(nb)
    local env = nb.env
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
    env:dispose()
    vim.wait(50, function() return not nb.env end)
  end,

  ["branches expand inline and never enter the manifest draft"] = function()
    local api = vim.api
    local sent = {}
    local nb = { uri = "marimo://test/env-inline", program = { model = ready() } }
    function nb.program:dispatch(msg) sent[#sent + 1] = msg.payload end
    require("marimo.ui.env").open(nb)
    local env = nb.env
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
    env:dispose()
    vim.wait(50, function() return nb.env == nil end)
  end,

  ["shared floating menus use the same frame and show their title above the first row"] = function()
    local api, palette = vim.api, require("marimo.ui.palette")
    local previous = vim.o.winborder
    vim.o.winborder = "none"
    local nb = { uri = "marimo://test/env-frame", program = { model = ready(), dispatch = function() end } }
    require("marimo.ui.env").open(nb)
    local env = nb.env
    env:receive({ snapshot = { backend = "uv", roots = {}, nodes = {}, rows = { "marimo" }, manifest = "" } })
    local function frame(win)
      local c = api.nvim_win_get_config(win)
      return { c.width, c.height, c.row, c.col, c.border }
    end
    local first = frame(env.win)
    assert(type(first[5]) == "table")
    local ns = api.nvim_get_namespaces()["marimo.env.header"]
    local header = api.nvim_buf_get_extmark_by_id(env.buffers.rows, ns, 1, { details = true })[3]
    local headings = header.virt_lines
    t.eq("  Packages:", headings[#headings][1][1], "the heading sits immediately above the first package")
    t.eq(#headings, api.nvim_win_call(env.win, vim.fn.winsaveview).topfill)
    t.eq({ "marimo" }, api.nvim_buf_get_lines(env.buffers.rows, 0, -1, false))
    env:dispose()
    vim.wait(50, function() return nb.env == nil end)
    palette.show("Variables", function(put) put(2, { { "x = 1" } }) end)
    t.eq(first, frame(api.nvim_get_current_win()))
    keys("q")
    vim.o.winborder = previous
  end,

  ["sync progress follows only the accepted scratch run and does not replay reports"] = function()
    local model = ready()
    model.language_servers = false
    local start = app.update(model, Msg.invoked_env({ operation = "write" }))
    t.eq({ type = "env_progress", text = "Syncing…" }, start[1])
    local serial = start[2].serial
    app.update(model, Msg.got_env_run(serial, { ok = true, data = { id = "run" } }))
    local function console(seq, text)
      return t.event("console", { id = "log" .. seq, execution_id = "scratch", seq = seq, content = { kind = "text", stream = "stdout", text = text } })
    end
    local reports = app.update(model, Msg.received_events({
      t.event("execution", { id = "scratch", run_id = "run", runtime_id = "kernel", state = { status = "running" } }),
      console(1, 'marimo.nvim/env-progress [1,"Installing click"]\nmarimo.nvim/env-progress [2,"Installed click 8.1"]\n'),
    }))
    t.eq({ "Installing click", "Installed click 8.1" }, vim.tbl_map(function(cmd) return cmd.text end, reports))
    t.eq({}, app.update(model, Msg.received_events({})))
    local done = app.update(model, Msg.received_events({ console(2, 'marimo.nvim/env {}\n') }))
    t.eq({ { type = "env_result", value = { runtime = "kernel" } } }, done)
  end,
  ["environment reads require a ready runtime and execution permission"] = function()
    local model = ready()
    model.ops["runtime.execute"] = nil
    assert(app.update(model, Msg.invoked_env({}))[1].value.error:find("runtime.execute", 1, true))
    model.ops["runtime.execute"] = true
    model.records.runtime = {}
    assert(app.update(model, Msg.invoked_env({}))[1].value.error:find("running kernel"))
  end,

  ["environment scratch output is matched to the accepted run even when it arrives first"] = function()
    local model = ready()
    local serial = begin(model)
    local function execution(id)
      return { id = id, run_id = id, runtime_id = "kernel", state = { status = "running" } }
    end
    local function console(run, seq, text)
      return { id = run .. seq, execution_id = run, seq = seq, content = { kind = "text", stream = "stdout", text = text } }
    end
    local responses = app.update(model, Msg.received_events({
      t.event("execution", execution("other")), t.event("console", console("other", 1, 'marimo.nvim/env {"error":"wrong run"}\n')),
      t.event("execution", execution("ours")), t.event("console", console("ours", 2, 'true}\n')),
      t.event("console", console("ours", 1, 'marimo.nvim/env {"matched":')),
    }))
    assert(not vim.iter(responses):any(function(cmd) return cmd.type == "env_result" end))
    local answer = app.update(model, Msg.got_env_run(serial, { ok = true, data = { id = "ours" } }))
    t.eq({ matched = true, runtime = "kernel" }, answer[1].value)
    t.eq(nil, model.env_request)
  end,

  ["a late scratch reply cannot finish a new request after a disconnect"] = function()
    local model = ready()
    local old = begin(model)
    t.eq("env_result", app.update(model, Msg.lost_connection())[1].type)
    model.phase = "live"
    local new = begin(model)
    t.eq({}, app.update(model, Msg.got_env_run(old, { ok = false, message = "late" })))
    t.eq(new, model.env_request.serial)
    local response = app.update(model, Msg.got_env_run(new, { ok = false, message = "denied" }))
    t.eq("denied", response[1].value.error)
    t.eq(nil, model.env_request)
  end,

  ["a draft cannot be sent to a replacement kernel"] = function()
    local model = ready()
    local result = app.update(model, Msg.invoked_env({ operation = "write" }, "another-kernel"))
    t.eq("env_result", result[1].type)
    assert(result[1].value.error:find("kernel changed"))
    t.eq(nil, model.env_request)
  end,
}
