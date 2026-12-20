local t = require("helpers")
local Model = require("marimo.app.model")
local Msg = require("marimo.app.msg")
local app = require("marimo.app.update")
local view = require("marimo.app.view").view

local update = app.update

local function ok(data) return { ok = true, status = 200, data = data } end
local function problem(kind, extra)
  return { ok = false, status = 409, message = kind, problem = vim.tbl_extend("force", { type = "urn:marimo:problem:" .. kind }, extra or {}) }
end

--- Edit cell `a` locally and let the pause send it. Returns the request.
local function edit(model, code)
  update(model, Msg.opened_editor("a"))
  update(model, Msg.changed_draft("a", code))
  return update(model, Msg.paused_editing())[1]
end

--- Edit cell `a` and have the host change the same line. Returns the commands
--- the host's change produced.
local function conflict(model)
  update(model, Msg.opened_editor("a"))
  update(model, Msg.changed_draft("a", "x = 7"))
  return update(model, Msg.received_events({ t.event("cell", t.cell("a", "x = 9", 2)), t.event("document", t.document({ "a", "b" }, 2, false)) }))
end

local function kinds(cmds) return vim.tbl_map(function(cmd) return cmd.type end, cmds) end

--- The host's acceptance of an edit to cell `a` at `version`.
local function accepted(version)
  return ok({ document = t.document({ "a", "b" }, version, false), cells = { a = { etag = "a-" .. version, version = version, code_fingerprint = "fp" } } })
end

return {
  ["every message has a handler, and no handler lacks a message"] = function()
    local handled = app.handled()
    table.sort(handled)
    local messages = vim.tbl_keys(Msg)
    table.sort(messages)
    t.eq(messages, handled)
  end,

  ["a snapshot makes the notebook live and drawable"] = function()
    local model = t.live()
    t.eq("live", model.phase)
    local frame = view(model)
    t.eq({ "a", "b" }, frame.order)
    t.eq({ "y = x + 1", "y" }, frame.cells.b.lines)
  end,

  ["the view does not change the model"] = function()
    local model = t.live()
    edit(model, "x = 2")
    local before = vim.deepcopy(model)
    view(model)
    t.eq(before, model)
  end,

  ["a cell keeps showing its last result while it runs again"] = function()
    local model = t.live()
    local old, new = { mimetype = "image/png", data = t.png(640, 480) }, { mimetype = "image/png", data = t.png(800, 600) }
    update(model, Msg.received_events(t.result("a", "x = 1", old)))
    local function shown() return view(model).cells.a end

    -- The host removes the old output and execution before the new one starts.
    update(model, Msg.received_events({
      { name = "output.removed", data = { id = "o-a" } },
      { name = "execution.removed", data = { id = "e-a" } },
      t.event("execution", { id = "e2", cell_id = "a", runtime_id = "r1", code_fingerprint = "fp:x = 1", created_at = "2", state = { status = "running" } }),
    }))
    t.eq({ { { kind = "media", media = old } }, "…" }, { shown().outputs, shown().sign[1] }, "the old picture stays, marked as running")

    -- The new execution shows something, and that takes over at once.
    update(model, Msg.received_events({ t.event("output", { id = "o2", execution_id = "e2", media = new }) }))
    t.eq({ { kind = "media", media = new } }, shown().outputs)

    -- A later run that shows nothing ends with nothing shown.
    update(model, Msg.received_events({
      t.event("execution", { id = "e2", cell_id = "a", runtime_id = "r1", code_fingerprint = "fp:x = 1", created_at = "2", state = { status = "completed", outcome = { kind = "succeeded" }, depends_on = {} } }),
      { name = "output.removed", data = { id = "o2" } },
      { name = "execution.removed", data = { id = "e2" } },
      t.event("execution", { id = "e3", cell_id = "a", runtime_id = "r1", code_fingerprint = "fp:x = 1", created_at = "3", state = { status = "completed", outcome = { kind = "succeeded" }, depends_on = {} } }),
    }))
    t.eq({}, shown().outputs)
  end,

  ["console media, text and the final value retain their MIME types and order"] = function()
    local model = t.live()
    local plot = { mimetype = "application/vnd.marimo+mimebundle", data = vim.json.encode({ ["image/png"] = t.png(640, 120), ["text/plain"] = "Plot" }) }
    local custom = { mimetype = "application/x-example", data = "opaque payload" }
    local final = { mimetype = "text/markdown", data = "**Done**" }
    local events = t.result("a", "x = 1", final)
    events[#events + 1] = t.event("console", { id = "custom", execution_id = "e-a", seq = 2, content = { kind = "media", media = custom } })
    events[#events + 1] = t.event("console", { id = "caption", execution_id = "e-a", seq = 1, content = { kind = "text", stream = "stdout", text = "between\n" } })
    events[#events + 1] = t.event("console", { id = "plot", execution_id = "e-a", seq = 0, content = { kind = "media", media = plot } })
    update(model, Msg.received_events(events))
    local parts = vim.tbl_map(function(item) return { kind = "media", media = item } end, { plot, { mimetype = "text/plain", data = "between\n" }, custom, final })
    t.eq(parts, view(model).cells.a.outputs)
  end,

  ["a pause sends the edited cell against the version it was based on"] = function()
    local model = t.live()
    local request = edit(model, "x = 2")
    t.eq("notebook.edit", request.op)
    t.eq({ { kind = "replace_cell", base_etag = "a-1", cell = { id = "a", code = "x = 2", name = "_", config = { disabled = false, hide_code = false } } } }, request.body.changes)
    t.eq("sending", model.sync.state)

    update(model, request.reply(accepted(2)))
    t.eq({ "idle", true }, { model.sync.state, model.sync.unsaved })
    t.eq({ "x = 2", "a-2" }, { model.records.cell.a.code, model.drafts.a.base.etag })
    t.eq(false, Model.dirty(model, "a"))
  end,

  ["typing during a request is sent once the request lands"] = function()
    local model = t.live()
    local request = edit(model, "x = 2")
    update(model, Msg.changed_draft("a", "x = 3"))
    t.eq({}, update(model, Msg.paused_editing()), "nothing is sent while one is in flight")
    local cmds = update(model, request.reply(accepted(2)))
    t.eq("x = 3", cmds[1].body.changes[1].cell.code)
    t.eq("a-2", cmds[1].body.changes[1].base_etag)
  end,

  ["a run waits for the host to accept local edits"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 2"))
    local cmds = update(model, Msg.invoked_run_cells({ "a" }, false))
    t.eq({ "notebook.edit" }, vim.tbl_map(function(cmd) return cmd.op end, cmds))
    cmds = update(model, cmds[1].reply(accepted(2)))
    t.eq("runtime.run", cmds[1].op)
    t.eq({ { id = "a", etag = "a-2" } }, cmds[1].body.cells)
  end,

  ["a run waits for kernel startup and retries once"] = function()
    local model = t.live()
    local run = update(model, Msg.invoked_run_cells({ "a" }, false))[1]
    local start = t.of(update(model, run.reply(problem("no-runtime"))), "request")[1]
    t.eq("runtime.start", start.op)
    local frame = view(model)
    t.eq({ "○ starting kernel", "…", "○" }, { frame.status, frame.cells.a.sign[1], frame.cells.b.sign[1] })
    local starting = { id = "r1", state = { status = "starting" } }
    t.eq({}, update(model, Msg.received_events({ t.event("runtime", starting) })))
    local ready = { id = "r1", state = { status = "ready" } }
    local submit = t.of(update(model, Msg.received_events({ t.event("runtime", ready) })), "request")[1]
    t.eq("runtime.run", submit.op)
    t.eq(nil, model.pending_run)
    t.eq({}, update(model, start.reply(ok(starting))), "a late reply cannot restart progress")
    t.eq("notify", update(model, submit.reply(problem("no-runtime")))[1].type)
  end,

  ["the notebook status follows its kernel and connection"] = function()
    local model = t.live()
    local function runtime(id, state)
      update(model, Msg.received_events({ t.event("runtime", { id = id, created_at = id, state = state }) }))
      return view(model).status
    end
    t.eq("○ no kernel", view(model).status)
    t.eq("● ready", runtime("r1", { status = "ready" }))
    update(model, Msg.received_events({ t.event("run", { id = "run1", state = { status = "queued" }, origin = { kind = "cells", cell_ids = { "a" } } }) }))
    t.eq({ "… queued 1 cell", "… Queued" }, { view(model).status, view(model).kernel_status })
    t.eq("○ stopping", runtime("r1", { status = "stopping" }))
    t.eq("○ no kernel", runtime("r1", { status = "ended", outcome = { kind = "stopped" } }))
    t.eq("! kernel failed", runtime("r2", { status = "ended", outcome = { kind = "failed", message = "boom" } }))
    update(model, Msg.lost_connection())
    t.eq("○ reconnecting", view(model).status)
  end,

  ["the statusline tracks work outside notebook cells"] = function()
    local model = t.live()
    local function send(kind, record) update(model, Msg.received_events({ t.event(kind, record) })) end
    local function run(status, runtime)
      send("run", { id = "scratch", runtime_id = runtime, origin = { kind = "code", code = "42" }, state = { status = status } })
      return view(model).kernel_status
    end
    send("runtime", { id = "kernel", state = { status = "starting", message = "Installing packages" } })
    t.eq("… Starting", view(model).kernel_status)
    send("runtime", { id = "kernel", state = { status = "ready" } })
    t.eq("● Ready", run("running", "previous-kernel"))
    t.eq("… Queued", run("queued", "kernel"))
    t.eq("… Running", run("running", "kernel"))
    t.eq("● Ready", run("completed", "kernel"))
  end,

  ["the host's analysis of the code is kept whole, replaced whole, and dropped on a reset"] = function()
    local model = t.live()
    local function analysis(etag, parents)
      return { notebook_id = "n1", document_etag = etag, cells = { a = { defs = { "x" }, refs = {}, parents = {}, diagnostics = {} }, b = { defs = { "y" }, refs = { "x" }, parents = parents, diagnostics = {} } } }
    end
    t.eq(nil, model.analysis, "a host that publishes none leaves none")
    update(model, Msg.received_events({ t.event("analysis", analysis("d1", { "a" })) }))
    t.eq({ "d1", { "a" } }, { model.analysis.document_etag, model.analysis.cells.b.parents })
    update(model, Msg.received_events({ t.event("analysis", analysis("d2", {})) }))
    t.eq({ "d2", {} }, { model.analysis.document_etag, model.analysis.cells.b.parents })
    update(model, Msg.received_events({ t.event("reset") }))
    t.eq(nil, model.analysis)
  end,

  ["what the host finds wrong with a cell is placed in the cell's source, with the other cells it names"] = function()
    local model = t.live()
    local function at(line, from, to) return { start = { line = line, character = from }, ["end"] = { line = line, character = to } } end
    local function analysed(found)
      local cells = {}
      for _, id in ipairs({ "a", "b" }) do
        cells[id] = { defs = {}, refs = {}, parents = {}, diagnostics = found[id] or {} }
      end
      update(model, Msg.received_events({ t.event("analysis", { notebook_id = "n1", document_etag = "d1", cells = cells }) }))
      local frame = view(model)
      return frame.cells.a.diagnostics, frame.cells.b.diagnostics
    end
    t.eq({ {}, {} }, { view(model).cells.a.diagnostics, view(model).cells.b.diagnostics }, "none without an analysis")
    -- As marimo 0.26 sends them: a finding lists every cell it involves, itself too,
    -- and a cycle has no place in the code and names cells by id in what it says.
    local twice = { { cell_id = "a", message = "Defines x", range = at(0, 0, 1) }, { cell_id = "b", message = "Defines x", range = at(1, 0, 1) } }
    local cycle = { { cell_id = "a", message = "Depends on b through p" }, { cell_id = "b", message = "Depends on a through q" } }
    local a, b = analysed({
      a = { { kind = "multiple-definitions", message = "Multiple cells define x", severity = "error", source = "marimo", range = at(0, 0, 1), related = twice } },
      b = { { kind = "cycle-dependencies", message = "This cell is in a cycle", severity = "warning", source = "marimo", related = cycle } },
    })
    t.eq({ { lnum = 0, col = 0, end_lnum = 0, end_col = 1, severity = "error", source = "marimo", code = "multiple-definitions", message = "Multiple cells define x\ncell 2: Defines x" } }, a)
    t.eq({ { lnum = 0, col = 0, end_lnum = 0, end_col = 0, severity = "warning", source = "marimo", code = "cycle-dependencies", message = "This cell is in a cycle\ncell 1: Depends on this cell through p\nthis cell: Depends on cell 1 through q" } }, b)
    -- The host counts UTF-16 units; Neovim wants bytes.
    update(model, Msg.received_events({ t.event("cell", t.cell("a", '"𝒳"; x = 1', 2)) }))
    a = analysed({ a = { { kind = "k", message = "m", severity = "hint", source = "marimo", range = at(0, 6, 7), related = {} } } })
    t.eq({ 8, 9 }, { a[1].col, a[1].end_col })
    -- A place past the end of what is here, as when a draft has lost lines, is kept inside it.
    a = analysed({ a = { { kind = "k", message = "m", severity = "hint", source = "marimo", range = at(7, 0, 40), related = {} } } })
    t.eq({ 0, 0, 0, 13 }, { a[1].lnum, a[1].col, a[1].end_lnum, a[1].end_col })
  end,

  ["host diagnostic ranges follow draft lines until the next analysis"] = function()
    local model = t.live()
    local function report(etag, line)
      local range = { start = { line = line, character = 0 }, ["end"] = { line = line, character = 1 } }
      local item = { kind = "test", message = "Unresolved name", severity = "error", source = "marimo", range = range }
      local analysis = {
        notebook_id = "n1", document_etag = etag,
        cells = { b = { defs = {}, refs = {}, diagnostics = { item } } },
      }
      update(model, Msg.received_events({ t.event("analysis", analysis) }))
    end
    local function position()
      local d = view(model).cells.b.diagnostics[1]
      return { d.lnum, d.end_lnum, d.end_col }
    end
    report("d1", 1)
    update(model, Msg.opened_editor("b"))
    local code = "# comment\ny = x + 1\ny"
    update(model, Msg.changed_draft("b", code))
    t.eq({ 2, 2, 1 }, position(), "inserting a line moves the finding before the host sees the edit")
    update(model, Msg.received_events({ t.event("cell", t.cell("b", code, 2)), t.event("document", t.document({ "a", "b" }, 2)) }))
    t.eq({ 2, 2, 1 }, position(), "accepting the edit does not change which source was analyzed")
    report("d2", 2)
    t.eq({ 2, 2, 1 }, position(), "the fresh range is already in the new coordinates")
    update(model, Msg.changed_draft("b", "y"))
    t.eq({ 0, 0, 1 }, position(), "deleting lines moves the finding back up")
    report("d1", 1)
    t.eq({ 0, 0, 0 }, position(), "a replay without matching source places the message on the cell")
  end,

  ["a language server is given every cell's text as it is here, each cell after the cells it depends on"] = function()
    local model = t.live()
    update(model, Msg.received_events({ t.event("cell", t.cell("c", "w = y", 1)), t.event("document", t.document({ "a", "b", "c" }, 2)) }))
    local function read() return vim.tbl_map(function(cell) return cell.uri:match("([^/]+)%.py$") end, view(model).document.cells) end
    local function analysed(parents)
      local cells = {}
      for id, of in pairs(parents) do
        cells[id] = { defs = {}, refs = {}, parents = of, diagnostics = {} }
      end
      update(model, Msg.received_events({ t.event("analysis", { notebook_id = "n1", document_etag = "d2", cells = cells }) }))
    end
    t.eq({ "a", "b", "c" }, read(), "as shown, with no analysis")
    analysed({ a = { "c" }, b = {}, c = { "b" } }) -- a reads from c, which reads from b
    t.eq({ "b", "c", "a" }, read())
    analysed({ a = { "b" }, b = { "a" }, c = {} })
    t.eq({ "b", "a", "c" }, read(), "a cycle has no order; every cell is still there, once")
    analysed({ a = { "gone", "c" } })
    t.eq({ "c", "a", "b" }, read(), "a cell the analysis does not know keeps its place")
    local document = view(model).document
    t.eq({ "marimo://host.json/n1", "marimo-notebook", "marimo://host.json/n1/cell/c.py", "python", "w = y" }, { document.uri, document.type, document.cells[1].uri, document.cells[1].language, document.cells[1].text })
    update(model, Msg.opened_editor("c"))
    update(model, Msg.changed_draft("c", "w = y + 1"))
    t.eq("w = y + 1", view(model).document.cells[1].text, "a draft is the cell's text")
    model.book = vim.tbl_extend("force", model.book, { file = "/work/demo.py" })
    t.eq("file:///work/demo.py", view(model).document.uri, "named for the file, where a server looks for the project")
  end,

  ["what a language server says of a cell is placed in the cell's source, by what the server counts in"] = function()
    local model = t.live()
    local function range(l1, c1, l2, c2) return { start = { line = l1, character = c1 }, ["end"] = { line = l2, character = c2 } } end
    update(model, Msg.received_events({ t.event("cell", { id = "a", notebook_id = "n1", version = 9, code = 'name = "é𝄞" + nope', config = {} }) }))
    -- `nope` starts after 12 UTF-16 units, 11 code points, 16 bytes.
    update(model, Msg.diagnosed_cell("sixteen", "a", { { range = range(0, 15, 0, 19), severity = 1, message = "unknown name", code = "E1", source = "S" } }, "utf-16"))
    update(model, Msg.diagnosed_cell("thirty-two", "a", { { range = range(0, 14, 0, 18), severity = 2, message = { kind = "markdown", value = "unknown *name*" } }, { range = range(7, 0, 7, 3), message = "past the end" } }, "utf-32"))
    local served = view(model).cells.a.served
    t.eq({ { lnum = 0, col = 18, end_lnum = 0, end_col = 22, severity = "error", message = "unknown name", source = "S", code = "E1" } }, served.sixteen)
    t.eq({ 18, 22, "warning", "unknown *name*", "thirty-two" }, { served["thirty-two"][1].col, served["thirty-two"][1].end_col, served["thirty-two"][1].severity, served["thirty-two"][1].message, served["thirty-two"][1].source })
    t.eq({ 0, "error" }, { served["thirty-two"][2].lnum, served["thirty-two"][2].severity }, "kept inside the text, and an error when the server does not say")
    -- A server says of the whole cell each time, and nothing is nothing.
    update(model, Msg.diagnosed_cell("sixteen", "a", {}, "utf-16"))
    t.eq(nil, view(model).cells.a.served.sixteen)
    update(model, Msg.restarted_servers())
    t.eq({}, view(model).cells.a.served)
  end,

  ["a kernel that becomes ready is asked which Python it runs in, once, and its answer is read from its console"] = function()
    local model = t.live()
    model.ops["runtime.execute"] = true
    local function runtime(id, status, at) return t.event("runtime", { id = id, notebook_id = "n1", created_at = at, state = { status = status } }) end
    local function asks(cmds)
      return #vim.tbl_filter(function(cmd) return cmd.type == "request" and cmd.op == "runtime.execute" end, cmds)
    end
    local function says(runtime_id, cell, text)
      return {
        t.event("execution", { id = "e-" .. runtime_id, run_id = "r1", runtime_id = runtime_id, cell_id = cell, state = { status = "running" } }),
        t.event("console", { id = "c-" .. runtime_id, execution_id = "e-" .. runtime_id, seq = 1, content = { kind = "text", stream = "stdout", text = text } }),
      }
    end
    t.eq(0, asks(update(model, Msg.received_events({ runtime("k1", "starting", "1") }))), "not before it is ready")
    local cmds = update(model, Msg.received_events({ runtime("k1", "ready", "1") }))
    t.eq(1, asks(cmds))
    t.eq(true, cmds[#cmds].body.code:find("sys.prefix", 1, true) ~= nil)
    t.eq(0, asks(update(model, Msg.received_events({ runtime("k1", "ready", "1") }))), "once")
    t.eq(nil, view(model).python, "unknown until it answers")
    local answer = 'marimo.nvim:environment:{"prefix": "/envs/k1", "executable": "/envs/k1/bin/python", "host": "box"}\n'
    t.eq({}, update(model, Msg.received_events(says("k1", "a", answer))), "a cell that prints the same words is not the answer")
    -- It names a path. Whether that is a path on this machine is looked for, once.
    local look = update(model, Msg.received_events(says("k1", nil, answer)))
    t.eq({ 1, "locate", "/envs/k1" }, { #look, look[1].type, look[1].path })
    t.eq({}, update(model, Msg.received_events({ runtime("k1", "ready", "1") })))
    t.eq(nil, view(model).python, "not a Python a server here can read until it is found here")
    t.eq({}, update(model, look[1].reply("box", true)))
    t.eq({ prefix = "/envs/k1", executable = "/envs/k1/bin/python" }, view(model).python)
    -- Another kernel takes its place: its Python is not known until it has been asked.
    t.eq(1, asks(update(model, Msg.received_events({ runtime("k2", "ready", "2") }))))
    t.eq(nil, view(model).python)
    -- This one runs on another machine, where the same path is another directory or none.
    look = update(model, Msg.received_events(says("k2", nil, 'marimo.nvim:environment:{"prefix": "/envs/k2", "host": "elsewhere"}\n')))
    local told = update(model, look[1].reply("box", true))
    t.eq({ 1, "notify", true }, { #told, told[1].type, told[1].text:find("another machine (elsewhere)", 1, true) ~= nil })
    t.eq(nil, view(model).python, "servers are left to find a Python themselves")
    -- And this one names a path that is not here.
    update(model, Msg.received_events({ runtime("k3", "ready", "3") }))
    look = update(model, Msg.received_events(says("k3", nil, 'marimo.nvim:environment:{"prefix": "/envs/k3", "host": "box"}\n')))
    told = update(model, look[1].reply("box", false))
    t.eq({ true, nil }, { told[1].text:find("/envs/k3", 1, true) ~= nil, view(model).python })
    -- The user is told why once, not for every kernel.
    update(model, Msg.received_events({ runtime("k4", "ready", "4") }))
    look = update(model, Msg.received_events(says("k4", nil, 'marimo.nvim:environment:{"prefix": "/envs/k3", "host": "box"}\n')))
    t.eq({}, update(model, look[1].reply("box", false)))
    model.language_servers = false
    t.eq(0, asks(update(model, Msg.received_events({ runtime("k5", "ready", "5") }))), "no code is run in a kernel for language servers that are turned off")
    model.language_servers = true
    model.ops["runtime.execute"] = nil
    t.eq(0, asks(update(model, Msg.received_events({ runtime("k6", "ready", "6") }))), "a host that does not let a client run code is not asked")
  end,

  ["a runtime that fails to start ends the wait"] = function()
    local model = t.live()
    local run = update(model, Msg.invoked_run_cells({ "a" }, false))[1]
    local start = t.of(update(model, run.reply(problem("no-runtime"))), "request")[1]
    update(model, start.reply(ok({ id = "r1", state = { status = "starting" } })))
    local ended = { id = "r1", state = { status = "ended", outcome = { kind = "failed", message = "no kernel" } } }
    local cmds = update(model, Msg.received_events({ t.event("runtime", ended) }))
    t.eq("failed", t.of(cmds, "progress")[1].status)
    t.eq("Runtime did not start: no kernel", t.of(cmds, "notify")[1].text)
    t.eq(nil, model.pending_run)
  end,

  ["a host decision is put to the user and its answer reused"] = function()
    local model = t.live()
    local run = update(model, Msg.invoked_run_cells({ "a" }, false))[1]
    local start = t.of(update(model, run.reply(problem("no-runtime"))), "request")[1]
    local decisions = { { id = "environment", prompt = "Where?", options = { { id = "sandbox", label = "Sandbox" } } } }
    local choose = update(model, start.reply(problem("decision-required", { decisions = decisions })))[1]
    t.eq({ "choose", "Where?", decisions[1].options }, { choose.type, choose.prompt, choose.options })
    local again = update(model, choose.reply("sandbox"))[1]
    t.eq({ decisions = { environment = "sandbox" } }, again.body)
  end,

  ["starting a kernel leaves cell execution to the user"] = function()
    local model = t.live()
    local start = update(model, Msg.invoked_runtime("runtime.start"))[1]
    local ready = { id = "r1", state = { status = "ready" } }
    t.eq({}, update(model, start.reply(ok(ready))))
    t.eq("● ready", view(model).status)
    t.eq(nil, model.pending_run)

    local again = update(model, Msg.invoked_runtime("runtime.start"))[1]
    local ended = { id = "r1", state = { status = "ended", outcome = { kind = "stopped" } } }
    update(model, Msg.received_events({ t.event("runtime", ended) }))
    t.eq({}, update(model, again.reply(ok(ready))))
    t.eq("○ no kernel", view(model).status, "a late reply cannot revive an ended kernel")
  end,

  ["runtime commands require a live notebook and the host's permission"] = function()
    for _, op in ipairs({ "runtime.start", "runtime.restart", "runtime.stop" }) do
      local model = t.live()
      model.ops[op] = nil
      t.eq("Host has not granted " .. op, update(model, Msg.invoked_runtime(op))[1].text)
      update(model, Msg.lost_connection())
      t.eq("Waiting for the notebook", update(model, Msg.invoked_runtime(op))[1].text)
    end
  end,

  ["cancel requires a target run and permission from a live host"] = function()
    local model = t.live()
    t.eq("No queued or running work to cancel for this cell", update(model, Msg.invoked_cancel())[1].text)
    model.ops["runtime.cancel"] = nil
    t.eq("Host has not granted runtime.cancel", update(model, Msg.invoked_cancel("run-b"))[1].text)
    update(model, Msg.lost_connection())
    t.eq("Waiting for the notebook", update(model, Msg.invoked_cancel("run-b"))[1].text)
  end,

  ["stop and restart cancel queued work and ignore replies from the previous kernel"] = function()
    for _, op in ipairs({ "runtime.stop", "runtime.restart" }) do
      local model = t.live()
      local run = update(model, Msg.invoked_run_cells({ "a" }, false))[1]
      local other_run = update(model, Msg.invoked_run_cells({ "b" }, false))[1]
      local start = t.of(update(model, run.reply(problem("no-runtime"))), "request")[1]
      local decisions = { { id = "environment", prompt = "Where?", options = { { id = "sandbox", label = "Sandbox" } } } }
      local choose = update(model, start.reply(problem("decision-required", { decisions = decisions })))[1]
      local lifecycle = t.of(update(model, Msg.invoked_runtime(op)), "request")[1]
      t.eq(op, lifecycle.op)
      t.eq(nil, model.pending_run)
      t.eq({}, update(model, other_run.reply(problem("no-runtime"))))
      t.eq({}, update(model, choose.reply("sandbox")))
      t.eq({}, update(model, lifecycle.reply(ok({}))))
      t.eq({}, update(model, Msg.received_events({ t.event("runtime", { id = "r2", state = { status = "ready" } }) })))
    end
  end,

  ["advancing after a run moves the user past the last cell, only from that cell"] = function()
    local model = t.live()
    update(model, Msg.received_events({ t.event("cell", t.cell("c", "z", 1)), t.event("document", t.document({ "a", "b", "c" }, 2)) }))
    local run = update(model, Msg.invoked_run_cells({ "a", "b" }, true))[1]
    local cmds = update(model, run.reply(ok({ id = "run1", state = { status = "queued" }, origin = { kind = "cells", cell_ids = { "a", "b" } } })))
    t.eq({ type = "select", id = "c", from = "b" }, cmds[1])
  end,

  ["a host edit to other lines merges into the draft"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("b"))
    update(model, Msg.changed_draft("b", "y = x + 1\ny  # mine"))
    update(model, Msg.received_events({ t.event("cell", t.cell("b", "y = x + 100\ny", 2)), t.event("document", t.document({ "a", "b" }, 2)) }))
    t.eq({ "y = x + 100\ny  # mine", false }, { model.drafts.b.text, model.drafts.b.conflict })
  end,

  ["a host edit to the same line is a conflict, reported once, that keeps the draft"] = function()
    local model = t.live()
    local cmds = conflict(model)
    t.eq({ "x = 7", true }, { model.drafts.a.text, model.drafts.a.conflict })
    t.eq({ "notify" }, kinds(cmds))
    t.eq({}, update(model, Msg.received_events({ t.event("document", t.document({ "a", "b" }, 3, false)) })), "not reported again")
    t.eq({}, update(model, Msg.paused_editing()), "the draft is not sent")
    update(model, Msg.invoked_reload("a", true))
    t.eq({ "x = 9", false }, { model.drafts.a.text, model.drafts.a.conflict })
  end,

  ["keeping a draft sends it as a change to the host's version"] = function()
    local model = t.live()
    conflict(model)
    update(model, Msg.invoked_keep("b"))
    t.eq(true, model.drafts.a.conflict, "another cell's conflict is untouched")
    update(model, Msg.invoked_keep("a"))
    local change = update(model, Msg.invoked_save())[1].body.changes[1]
    t.eq({ "a-2", "x = 7" }, { change.base_etag, change.cell.code })
    update(model, Msg.received_events({ t.event("cell", t.cell("a", "x = 10", 3)) }))
    t.eq(true, model.drafts.a.conflict, "a later host change to the same line conflicts again")
  end,

  ["a host change to the cell being typed in waits until typing stops"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("b"))
    update(model, Msg.began_typing("b"))
    update(model, Msg.changed_draft("b", "y = x + 1\ny  # mine"))
    local theirs = { t.event("cell", t.cell("b", "y = x + 100\ny", 2)), t.event("document", t.document({ "a", "b" }, 2, false)) }
    t.eq({}, update(model, Msg.received_events(theirs)))
    t.eq({ "y = x + 1\ny  # mine", "b-1" }, { model.drafts.b.text, model.drafts.b.base.etag }, "the draft is as the user typed it")
    t.eq({}, update(model, Msg.paused_editing()), "and is not sent against a version it has not seen")
    local request = update(model, Msg.stopped_typing("b"))[1]
    t.eq("y = x + 100\ny  # mine", model.drafts.b.text)
    t.eq({ "b-2", "y = x + 100\ny  # mine" }, { request.body.changes[1].base_etag, request.body.changes[1].cell.code })
  end,

  ["another cell is not held while one is typed in"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.opened_editor("b"))
    update(model, Msg.began_typing("b"))
    update(model, Msg.received_events({ t.event("cell", t.cell("a", "x = 9", 2)), t.event("document", t.document({ "a", "b" }, 2)) }))
    t.eq("x = 9", model.drafts.a.text)
  end,

  ["the host accepting what was typed is not held"] = function()
    local model = t.live()
    update(model, Msg.began_typing("a"))
    local request = edit(model, "x = 2")
    update(model, Msg.changed_draft("a", "x = 23"))
    -- The event for our own edit arrives before its reply.
    update(model, Msg.received_events({ t.event("cell", t.cell("a", "x = 2", 2)), t.event("document", t.document({ "a", "b" }, 2, false)) }))
    t.eq({ "x = 23", "a-2" }, { model.drafts.a.text, model.drafts.a.base.etag })
    local again = update(model, request.reply(accepted(2)))
    t.eq({}, again, "the rest waits for the next pause")
    t.eq("a-2", update(model, Msg.paused_editing())[1].body.changes[1].base_etag)
  end,

  ["a refused edit to the cell being typed in waits too, and blocks nothing"] = function()
    local model = t.live()
    update(model, Msg.began_typing("a"))
    local request = edit(model, "x = 2")
    local now = t.cell("a", "x = 9", 2)
    local cmds = update(model, request.reply(problem("precondition-failed", { document = t.document({ "a", "b" }, 2, false), cell = now, index = 0 })))
    t.eq({ {}, "idle", "x = 2" }, { cmds, model.sync.state, model.drafts.a.text })
    t.eq({ "notify" }, kinds(update(model, Msg.stopped_typing("a"))), "the conflict shows once typing stops")
    t.eq(true, model.drafts.a.conflict)
  end,

  ["a run or a save does not wait for typing to stop"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("b"))
    update(model, Msg.began_typing("b"))
    update(model, Msg.changed_draft("b", "y = x + 1\ny  # mine"))
    update(model, Msg.received_events({ t.event("cell", t.cell("b", "y = x + 100\ny", 2)), t.event("document", t.document({ "a", "b" }, 2, false)) }))
    local request = update(model, Msg.invoked_run_cells({ "b" }, false))[1]
    t.eq({ "notebook.edit", "y = x + 100\ny  # mine" }, { request.op, request.body.changes[1].cell.code })
    t.eq("b", model.typing, "later changes are held again")
  end,

  ["a cell another client changed is marked, with its new lines, until the user leaves it"] = function()
    local model = t.live()
    local function cell_event(cell, request_id) return { name = "cell", data = { cell = cell, request_id = request_id } } end
    update(model, Msg.received_events({ cell_event(t.cell("b", "y = x + 100\ny", 2), "them-1") }))
    update(model, Msg.received_events({ cell_event(t.cell("b", "y = x + 100\ny\nprint(y)", 3), "them-2") }))
    local cells = view(model).cells
    t.eq({ nil, { [1] = true, [3] = true } }, { cells.a.changed, cells.b.changed }, "against the source the user last saw")
    update(model, Msg.received_events({ cell_event(t.cell("a", "x = 2", 2), "me-7") }))
    t.eq(nil, view(model).cells.a.changed, "our own change is not marked")
    update(model, Msg.received_events({ cell_event(t.cell("new", "z = 1", 1), "them-3"), t.event("document", t.document({ "a", "b", "new" }, 4)) }))
    t.eq({ [1] = true }, view(model).cells.new.changed, "a cell another client added is")
    update(model, Msg.left_cell("b"))
    t.eq(nil, view(model).cells.b.changed)
  end,

  ["a new cell needs a run from the first keystroke, and still does once the host has the text"] = function()
    local model = t.live()
    update(model, Msg.received_events({ t.event("cell", t.cell("new", "", 1)), t.event("document", t.document({ "a", "b", "new" }, 2)) }))
    local function shown() return view(model).cells.new end
    t.eq({ nil, nil }, { shown().accent, shown().sign }, "empty: nothing to run")
    update(model, Msg.opened_editor("new"))
    update(model, Msg.changed_draft("new", "z = 1"))
    local typed = shown()
    t.eq({ "stale", false, "○" }, { typed.accent, typed.settling, typed.sign[1] })
    local request = update(model, Msg.paused_editing())[1]
    update(model, request.reply(ok({ document = t.document({ "a", "b", "new" }, 3, false), cells = { new = { etag = "new-2", version = 2, code_fingerprint = "fp" } } })))
    t.eq(false, Model.dirty(model, "new"))
    t.eq(typed, shown(), "the same before and after the host accepts it")
  end,

  ["a conflict in one cell does not hold back another"] = function()
    local model = t.live()
    conflict(model)
    update(model, Msg.opened_editor("b"))
    update(model, Msg.changed_draft("b", "y = 5"))
    local request = update(model, Msg.paused_editing())[1]
    t.eq({ "b" }, vim.tbl_map(function(change) return change.cell.id end, request.body.changes))
  end,

  ["saving with a conflict saves the other cells and says what was left out"] = function()
    local model = t.live()
    conflict(model)
    local cmds = update(model, Msg.invoked_save())
    t.eq({ "request", "notify" }, kinds(cmds))
    t.eq({ "notebook.save", "error" }, { cmds[1].op, cmds[2].level })
    t.eq(true, view(model).modified, "the draft is still unsaved")
  end,

  ["a cell in conflict is not run, and the others are"] = function()
    local model = t.live()
    conflict(model)
    t.eq({ "notify" }, kinds(update(model, Msg.invoked_run_cells({ "a" }, false))))
    local cmds = update(model, Msg.invoked_run_all())
    t.eq({ "notify", "request" }, kinds(cmds))
    t.eq({ { id = "b", etag = "b-1" } }, cmds[2].body.cells)
  end,

  ["a stale precondition that conflicts leaves that cell behind and sends the rest"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 7"))
    update(model, Msg.opened_editor("b"))
    update(model, Msg.changed_draft("b", "y = 5"))
    local request = update(model, Msg.invoked_save())[1]
    t.eq(2, #request.body.changes)
    local now = t.cell("a", "x = 9", 2)
    local cmds = update(model, request.reply(problem("precondition-failed", { document = t.document({ "a", "b" }, 2, false), cell = now, index = 0 })))
    t.eq({ "notify", "request" }, kinds(cmds))
    t.eq({ "b" }, vim.tbl_map(function(change) return change.cell.id end, cmds[2].body.changes))
    t.eq(true, model.sync.want_save, "the save still follows")
  end,

  ["a late refusal keeps the newer cell that the draft was merged with"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("b"))
    update(model, Msg.changed_draft("b", "y = x + 1\ny  # mine"))
    local request = update(model, Msg.paused_editing())[1]
    local stale = problem("precondition-failed", { document = t.document({ "a", "b" }, 2), cell = t.cell("b", "y = x + 2\ny", 2) })
    local latest = t.cell("b", "y = x + 3\ny", 3)
    update(model, Msg.received_events({ t.event("cell", latest), t.event("document", t.document({ "a", "b" }, 3)) }))

    local retry = update(model, request.reply(stale))[1].body.changes[1]
    t.eq(latest, model.records.cell.b)
    t.eq({ "b-3", "y = x + 3\ny  # mine" }, { retry.base_etag, retry.cell.code })
    t.eq("sending", model.sync.state)
  end,

  ["a refusal that arrives after the event showing the conflict does not stop other cells"] = function()
    local model = t.live()
    local request = edit(model, "x = 7")
    -- Another client's edit to the same line is published before our refusal comes back.
    local now = t.cell("a", "x = 9", 2)
    update(model, Msg.received_events({ t.event("cell", now), t.event("document", t.document({ "a", "b" }, 2, false)) }))
    t.eq(true, model.drafts.a.conflict)
    t.eq({}, update(model, request.reply(problem("precondition-failed", { document = t.document({ "a", "b" }, 2, false), cell = now, index = 0 }))))
    t.eq("idle", model.sync.state)
    update(model, Msg.opened_editor("b"))
    update(model, Msg.changed_draft("b", "y = 5"))
    t.eq("request", update(model, Msg.paused_editing())[1].type, "the next pause still sends")
  end,

  ["a cell removed and put back as it was leaves its draft nothing to settle"] = function()
    local model = t.live()
    local request = edit(model, "x = 1  # mine")
    local stale = problem("precondition-failed", { document = t.document({ "a", "b" }, 2), cell = t.cell("a", "x = 2", 2) })
    update(model, Msg.received_events({ { name = "cell.removed", data = { id = "a" } }, t.event("document", t.document({ "b" }, 3)) }))
    update(model, request.reply(stale))
    t.eq(nil, model.records.cell.a, "a late refusal cannot bring back a deleted cell")
    t.eq({ true, true }, { model.drafts.a.orphan, model.drafts.a.conflict })
    update(model, Msg.received_events({ t.event("cell", t.cell("a", "x = 1", 1)), t.event("document", t.document({ "a", "b" }, 4)) }))
    t.eq({ false, false }, { model.drafts.a.orphan, model.drafts.a.conflict })
    t.eq("x = 1  # mine", update(model, Msg.paused_editing())[1].body.changes[1].cell.code)
  end,

  ["a change to the cells that the document outran is worked out again, once"] = function()
    local model = t.live()
    local first = update(model, Msg.invoked_move_cells({ "a" }, 1))[1]
    t.eq(1, model.restructuring)
    local moved = t.document({ "b", "a" }, 5)
    local again = update(model, first.reply(problem("precondition-failed", { document = moved, index = 0 })))
    t.eq({}, again, "another client had already made the same move")
    local delete = update(model, Msg.invoked_delete_cells({ "b" }))[1]
    local changed = t.cell("b", "y = 9", 6)
    local retry = update(model, delete.reply(problem("precondition-failed", { document = t.document({ "b", "a" }, 6), cell = changed, index = 0 })))[1]
    t.eq("b-6", retry.body.changes[1].base_etag, "against the cell as it now is")
    t.eq({ "notify" }, kinds(update(model, retry.reply(problem("precondition-failed", { document = t.document({ "b", "a" }, 7), cell = changed, index = 0 })))), "a second refusal is reported")
    t.eq(0, model.restructuring)
  end,

  ["a refused edit that no merge resolves is not sent again"] = function()
    local model = t.live()
    local request = edit(model, "x = 2")
    local cmds = update(model, request.reply(problem("precondition-failed", { document = t.document({ "a", "b" }, 1), index = 0 })))
    t.eq({ "notify" }, kinds(cmds))
    t.eq("blocked", model.sync.state)
    t.eq({}, update(model, Msg.paused_editing()), "a pause does not retry")
    t.eq("request", update(model, Msg.invoked_save())[1].type, "saving does")
  end,

  ["a stale precondition that merges is sent again"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("b"))
    update(model, Msg.changed_draft("b", "y = x + 1\ny  # mine"))
    local request = update(model, Msg.paused_editing())[1]
    local now = t.cell("b", "y = x + 100\ny", 2)
    local cmds = update(model, request.reply(problem("precondition-failed", { document = t.document({ "a", "b" }, 2), cell = now, index = 0 })))
    t.eq({ "b-2", "y = x + 100\ny  # mine" }, { cmds[1].body.changes[1].base_etag, cmds[1].body.changes[1].cell.code })
  end,

  ["saving follows the edit it depends on"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 2"))
    local request = update(model, Msg.invoked_save())[1]
    t.eq("notebook.edit", request.op)
    local save = update(model, request.reply(accepted(2)))[1]
    t.eq({ "notebook.save", "d2" }, { save.op, save.headers["If-Match"] })
    update(model, save.reply(ok({ document = t.document({ "a", "b" }, 2), cells = {} })))
    t.eq({ false, false }, { model.sync.saving, model.sync.unsaved })
  end,

  ["adding a cell places it below the selection and selects it on arrival"] = function()
    local model = t.live()
    local request = update(model, Msg.invoked_insert("a", false, { { id = "new", code = "" } }))[1]
    t.eq({ "create_cell", "set_order" }, vim.tbl_map(function(change) return change.kind end, request.body.changes))
    t.eq({ "a", "new", "b" }, request.body.changes[2].order)
    local cmds = update(model, Msg.received_events({ t.event("cell", t.cell("new", "", 2)), t.event("document", t.document({ "a", "new", "b" }, 2)) }))
    t.eq({ { type = "select", id = "new" } }, cmds)
  end,

  ["cells are added above, at the end, and several at once in order"] = function()
    local model = t.live()
    local function order(msg)
      local changes = update(model, msg)[1].body.changes
      return changes[#changes].kind == "set_order" and changes[#changes].order or "appended"
    end
    t.eq({ "new", "a", "b" }, order(Msg.invoked_insert("a", true, { { id = "new", code = "" } })))
    t.eq("appended", order(Msg.invoked_insert("", false, { { id = "new", code = "" } })), "no cell to go beside: the end")
    t.eq({ "a", "p1", "p2", "b" }, order(Msg.invoked_insert("a", false, { { id = "p1", code = "1" }, { id = "p2", code = "2" } })))
  end,

  ["a deleted cell comes back on undo where it was, with what the user had typed, and goes again on redo"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 2  # unsent"))
    local delete = update(model, Msg.invoked_delete_cells({ "a" }))[1]
    t.eq({ { kind = "delete_cell", id = "a", base_etag = "a-1" } }, delete.body.changes)
    t.eq({}, update(model, Msg.received_events({ { name = "cell.removed", data = { id = "a" } }, t.event("document", t.document({ "b" }, 2)) })), "no orphan is reported")
    local undo = update(model, Msg.invoked_undo())[1].body.changes
    t.eq({ "create_cell", "a", "x = 2  # unsent" }, { undo[1].kind, undo[1].cell.id, undo[1].cell.code })
    t.eq({ "a", "b" }, undo[2].order)
    update(model, Msg.received_events({ t.event("cell", t.cell("a", "x = 2  # unsent", 3)), t.event("document", t.document({ "a", "b" }, 3)) }))
    t.eq("delete_cell", update(model, Msg.invoked_redo())[1].body.changes[1].kind)
    update(model, Msg.received_events({ { name = "cell.removed", data = { id = "a" } }, t.event("document", t.document({ "b" }, 4)) }))
    t.eq("create_cell", update(model, Msg.invoked_undo())[1].body.changes[1].kind, "and back again")
  end,

  ["a change to the cells is unsaved work until the notebook is saved"] = function()
    local model = t.live()
    local move = update(model, Msg.invoked_move_cells({ "a" }, 1))[1]
    update(model, move.reply(ok({ document = t.document({ "b", "a" }, 2, false), cells = {} })))
    t.eq({ true, true }, { view(model).modified, Model.unsaved(model) })
  end,

  ["a new change to the cells forgets what was undone"] = function()
    local model = t.live()
    update(model, Msg.invoked_move_cells({ "a" }, 1))
    update(model, Msg.received_events({ t.event("document", t.document({ "b", "a" }, 2)) }))
    update(model, Msg.invoked_undo())
    update(model, Msg.received_events({ t.event("document", t.document({ "a", "b" }, 3)) }))
    update(model, Msg.invoked_delete_cells({ "b" }))
    t.eq({ "notify" }, kinds(update(model, Msg.invoked_redo())))
  end,

  ["a cell moves by a count, stops at the ends, and moves back on undo"] = function()
    local model = t.live()
    update(model, Msg.received_events({ t.event("cell", t.cell("c", "z", 1)), t.event("document", t.document({ "a", "b", "c" }, 2)) }))
    t.eq({ "b", "c", "a" }, update(model, Msg.invoked_move_cells({ "a" }, 5))[1].body.changes[1].order)
    update(model, Msg.received_events({ t.event("document", t.document({ "b", "c", "a" }, 3)) }))
    t.eq({}, update(model, Msg.invoked_move_cells({ "a" }, 1)), "already last")
    t.eq({ "a", "b", "c" }, update(model, Msg.invoked_undo())[1].body.changes[1].order)
  end,

  ["a refused change to the cells is forgotten, and a cell it was to remove keeps its draft"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 2"))
    local delete = update(model, Msg.invoked_delete_cells({ "a" }))[1]
    t.eq(nil, model.drafts.a)
    t.eq({ "notify" }, kinds(update(model, delete.reply(problem("precondition-failed")))))
    t.eq({ "x = 2", 0 }, { model.drafts.a.text, #model.undo })
  end,

  ["a rename retries against new host source but respects a competing name"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 2  # unsent"))
    local request = update(model, Msg.invoked_rename_cell("a", "_", "load_data"))[1]
    t.eq("x = 1", request.body.changes[1].cell.code)
    local newer = t.cell("a", "x = 3", 2)
    newer.config.hide_code = true
    local stale = problem("precondition-failed", { document = t.document({ "a", "b" }, 2), cell = newer })
    local retry = update(model, request.reply(stale))[1].body.changes[1]
    t.eq({ "a-2", "x = 3", true, "load_data" }, { retry.base_etag, retry.cell.code, retry.cell.config.hide_code, retry.cell.name })
    t.eq("x = 2  # unsent", model.drafts.a.text)

    model = t.live()
    request = update(model, Msg.invoked_rename_cell("a", "_", "load_data"))[1]
    local renamed = t.cell("a", "x = 3", 3)
    renamed.name = "other_name"
    update(model, Msg.received_events({ t.event("cell", renamed) }))
    t.eq({ "notify" }, kinds(update(model, request.reply(stale))))
    t.eq(0, #model.undo)
  end,

  ["a duplicate copies what the user sees"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 2"))
    t.eq("x = 2", update(model, Msg.invoked_duplicate_cell("a", "copy"))[1].body.changes[1].cell.code)
  end,

  ["a deleted cell with local edits keeps its draft"] = function()
    local model = t.live()
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 2"))
    local cmds = update(model, Msg.received_events({ { name = "cell.removed", data = { id = "a" } }, t.event("document", t.document({ "b" }, 2)) }))
    t.eq({ true, "x = 2" }, { model.drafts.a.orphan, model.drafts.a.text })
    t.eq("notify", cmds[1].type)
  end,

  ["a reset discards what the host said before"] = function()
    local model = t.live()
    update(model, Msg.received_events({ { name = "reset", data = {} } }))
    t.eq({ "snapshot", nil, {} }, { model.phase, model.doc, model.records.cell })
  end,

  ["a dropped stream is retried, and giving up closes the notebook"] = function()
    local model = t.live()
    update(model, Msg.lost_connection())
    t.eq("reconnecting", model.phase)
    t.eq({}, update(model, Msg.paused_editing()), "nothing is sent while disconnected")
    update(model, Msg.gave_up_reconnecting("Host disconnected"))
    t.eq("closed", model.phase)
    t.eq({ { type = "connect" } }, update(model, Msg.invoked_attach()))
  end,

  ["a notebook the host removed is closed"] = function()
    local model = t.live()
    local cmds = update(model, Msg.received_events({ { name = "notebook.removed", data = { id = "n1" } } }))
    t.eq({ "disconnect", "notify" }, vim.tbl_map(function(cmd) return cmd.type end, cmds))
    t.eq("closed", model.phase)
  end,

  ["closing the last window detaches only when no work would be lost"] = function()
    local model = t.live()
    t.eq({ { type = "detach" } }, update(model, Msg.closed_last_window()))
    update(model, Msg.opened_editor("a"))
    update(model, Msg.changed_draft("a", "x = 2"))
    t.eq({}, update(model, Msg.closed_last_window()))
    t.eq("notify", update(model, Msg.invoked_close())[1].type)
  end,

  ["the core touches neither the editor nor the network"] = function()
    local root = vim.fs.dirname(vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2))))
    for _, path in ipairs(vim.fn.glob(root .. "/lua/marimo/app/*.lua", false, true)) do
      local source = table.concat(vim.fn.readfile(path), "\n")
      for _, forbidden in ipairs({ "vim%.api", "vim%.uv", "vim%.cmd", "vim%.schedule", "vim%.notify", "vim%.ui", "vim%.wait", "vim%.defer_fn" }) do
        assert(not source:find(forbidden), vim.fs.basename(path) .. " uses " .. forbidden:gsub("%%", ""))
      end
    end
  end,
}
