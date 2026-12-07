-- The notebook buffer and cell editor, driven with keys. The host is absent:
-- events are fed straight to the loop, and requests go nowhere.
local t = require("helpers")
local Msg = require("marimo.app.msg")
local client = require("marimo.protocol.client")

local api = vim.api

local function keys(input) api.nvim_feedkeys(api.nvim_replace_termcodes(input, true, false, true), "mx", false) end

local attached ---@type marimo.Program?

--- Attach a notebook with three cells of one, three and one lines.
---@return marimo.Program
local function attach()
  client.stream = function() return { close = function() end } end
  client.request = function() end
  -- Wiping every buffer does not always wipe the notebook's (stable keeps
  -- it when the wipe starts from the editor window), so end the session too.
  if attached then attached:stop() end
  vim.cmd("silent! tabonly | silent! only | silent! %bwipeout!")
  local program = require("marimo.runtime").start(t.book, { live_edit = true, language_servers = true, decisions = {}, on_stop = function() end })
  program:dispatch(Msg.received_events({
    t.event("cell", t.cell("a", "x = 1", 1)),
    t.event("cell", t.cell("b", "y = x + 1\nz = y * 2\ny", 1)),
    t.event("cell", t.cell("c", "z", 1)),
    t.event("document", t.document({ "a", "b", "c" }, 1)),
    t.event("ready"),
  }))
  program:render()
  attached = program
  return program
end

local function topline(win) return api.nvim_win_call(win, vim.fn.winsaveview).topline end

local function statusline(win)
  return api.nvim_eval_statusline(vim.wo[win].statusline, { winid = win }).str
end

local function runtime_event(status, message)
  return Msg.received_events({ t.event("runtime", { id = "r1", state = { status = status, message = message } }) })
end

return {
  ["FileType can replace notebook and cell defaults, including cells loaded by a jump"] = function()
    local autocmd = api.nvim_create_autocmd("FileType", {
      pattern = { "marimo-notebook", "python" }, callback = function(event)
        if not api.nvim_buf_get_commands(event.buf, {}).MarimoRun then return end
        vim.keymap.set("n", "j", "gj", { buffer = event.buf })
        vim.keymap.del("n", "k", { buffer = event.buf })
      end,
    })
    local ok, err = pcall(function()
      local nb = attach().ui
      keys("<CR>")
      local opened = api.nvim_get_current_buf()
      local loaded = vim.fn.bufadd(nb.uri .. "/cell/b.py")
      vim.fn.bufload(loaded)
      for _, buf in ipairs({ nb.buf, opened, loaded }) do
        api.nvim_buf_call(buf, function()
          t.eq("gj", vim.fn.maparg("j", "n"))
          t.eq("", vim.fn.maparg("k", "n"))
        end)
      end
    end)
    api.nvim_del_autocmd(autocmd)
    assert(ok, err)
  end,

  ["a message that fails is reported, and the loop goes on to the next"] = function()
    local program = attach()
    local notify, said = vim.notify, {}
    vim.notify = function(text) said[#said + 1] = text end
    local ok, err = pcall(function()
      program:dispatch(Msg.received_events({ { name = "cell", data = {} } }))
      program:dispatch(Msg.received_events({ t.event("cell", t.cell("c", "w", 2)) }))
      vim.wait(100, function() return #said > 0 end, 5)
    end)
    vim.notify = notify
    assert(ok, err)
    t.eq({ 1, "w" }, { #said, program.model.records.cell.c.code })
    assert(said[1]:find("failed to handle received_events", 1, true), said[1])
  end,

  ["the notebook shows each cell's source between blank frame rows"] = function()
    local nb = attach().ui
    t.eq({ "", "x = 1", "", "", "", "y = x + 1", "z = y * 2", "y", "", "", "", "z", "", "", "" }, api.nvim_buf_get_lines(nb.buf, 0, -1, false))
    t.eq("a", nb.selected)
  end,

  ["arrow keys and j/k select cells, and Enter edits the selected one"] = function()
    local nb = attach().ui
    keys("2<Down>")
    t.eq({ "c", nb.frame.by_id.c.header }, { nb.selected, vim.fn.line(".") })
    keys("<Up>")
    t.eq("b", nb.selected)
    keys("<CR>")
    t.eq("b", nb.float and nb.float.id)
    t.eq({ "y = x + 1", "z = y * 2", "y" }, api.nvim_buf_get_lines(0, 0, -1, false))
    keys("<Esc>")
    t.eq({ nil, "b" }, { nb.float, nb.selected })
  end,

  ["adding and removing source lines keeps the editor aligned between redraws"] = function()
    local program = attach()
    vim.cmd("tab split")
    local parent = api.nvim_get_current_win()
    vim.wo[parent][0].number = true
    vim.wo[parent][0].foldcolumn = "1"
    vim.wo[parent][0].winbar = "Notebook"
    vim.cmd.redraw()
    keys("j<CR>")
    vim.cmd.redraw()
    local win = program.ui.float.win
    local width = api.nvim_win_get_width(win)
    local first = program.ui.frame.by_id.b.first
    local source = vim.fn.screenpos(parent, first, 1)
    for _, edit in ipairs({ "oNotes<Esc>", "dd" }) do
      keys(edit)
      program:render()
      t.eq(width, api.nvim_win_get_width(win), "width before the notebook gutter is redrawn")
      vim.cmd.redraw()
      t.eq(source, vim.fn.screenpos(win, 1, 1), "editor text stays over the notebook source")
    end
    vim.cmd.tabclose()
  end,

  ["the minimap opens beside a cell editor and reveals an offscreen search result"] = function()
    local program = attach()
    local nb = program.ui
    local parent = api.nvim_get_current_win()
    program:dispatch(Msg.received_events({ t.event("cell", t.cell("b", ("y = x + 1\n"):rep(60), 2)) }))
    program:render()
    keys("j<CR>")
    local editor = nb.float.win
    api.nvim_win_set_cursor(editor, { 2, 3 })
    keys("<leader>mm")
    local win, buf = nb.minimap.win, nb.minimap.buf
    t.eq(editor, api.nvim_get_current_win())
    t.eq({ 2, 3 }, api.nvim_win_get_cursor(editor))
    keys("<C-w>l")
    t.eq(win, api.nvim_get_current_win())
    t.eq(nil, nb.float)
    t.eq(2, api.nvim_win_get_cursor(win)[1])
    keys("k")
    vim.cmd.doautocmd("CursorMoved")
    t.eq({ win, "a" }, { api.nvim_get_current_win(), nb.selected })
    keys('/^z<CR>"ayy')
    t.eq("z\n", vim.fn.getreg("a"), "yanking an offscreen search result honors the named register")
    vim.cmd.doautocmd("CursorMoved")
    vim.cmd.redraw()
    t.eq({ win, "c" }, { api.nvim_get_current_win(), nb.selected })
    assert(vim.fn.screenpos(parent, nb.frame.by_id.c.first, 1).row > 0, "the selected cell's source is on screen")
    keys("f")
    t.eq({ parent, "c" }, { api.nvim_get_current_win(), nb.selected })
    keys("2k")
    t.eq(1, api.nvim_win_get_cursor(win)[1], "notebook motions update the sidebar")
    vim.cmd.MarimoMinimap()
    t.eq({ false, false }, { api.nvim_win_is_valid(win), api.nvim_buf_is_valid(buf) })
    t.eq(false, program.stopped)
  end,

  ["run keys take a count or a selection in the notebook and minimap, and Shift moves past the cells"] = function()
    local program = attach()
    local nb = program.ui
    local runs = {}
    client.request = function(_, request, reply)
      local ids = vim.tbl_map(function(cell) return cell.id end, request.body.cells)
      runs[#runs + 1] = ids
      local run = { id = "run" .. #runs, state = { status = "queued" }, origin = { kind = "cells", cell_ids = ids } }
      vim.schedule(function() reply({ ok = true, status = 200, data = run }) end)
    end
    local function settle()
      vim.wait(50, function() return false end, 5)
      vim.cmd.doautocmd("CursorMoved")
    end
    keys("Vj<C-CR>")
    keys("gg2<C-CR>")
    settle()
    t.eq({ { { "a", "b" }, { "a", "b" } }, "n" }, { runs, vim.fn.mode() })
    vim.cmd.MarimoMinimap()
    keys("<C-w>lgg")
    settle()
    keys("<S-CR>")
    settle()
    t.eq({ { "a" }, "b", 2 }, { runs[3], nb.selected, vim.fn.line(".") })
    keys("ggVj<S-CR>")
    settle()
    t.eq({ { "a", "b" }, "c", 3, nb.minimap.win }, { runs[4], nb.selected, vim.fn.line("."), api.nvim_get_current_win() })
  end,

  ["the minimap opens beside the cursor and keeps its graph mode through motions"] = function()
    local nb = attach().ui
    local parent = api.nvim_get_current_win()
    local cursor = { nb.frame.by_id.a.first, 2 }
    api.nvim_win_set_cursor(parent, cursor)
    vim.cmd.MarimoMinimap()
    local sidebar = nb.minimap
    local function selected_row()
      local ns = api.nvim_get_namespaces()["marimo-minimap"]
      for _, mark in ipairs(api.nvim_buf_get_extmarks(sidebar.buf, ns, 0, -1, { details = true, type = "virt_text" })) do
        if mark[4].line_hl_group == "MarimoMinimapSelected" then return mark[2] + 1 end
      end
    end
    t.eq({ parent, cursor, 1 }, { api.nvim_get_current_win(), api.nvim_win_get_cursor(parent), selected_row() })
    keys("j<C-w>l")
    t.eq({ sidebar.win, 2 }, { api.nvim_get_current_win(), selected_row() })
    keys("<CR>j")
    vim.cmd.doautocmd("CursorMoved")
    t.eq("c", nb.selected)
    t.eq(nil, selected_row(), "moving in the overview keeps the graph centered")
    keys("<CR>k")
    vim.cmd.doautocmd("CursorMoved")
    t.eq({ "b", 2 }, { nb.selected, selected_row() })
    keys("<CR><C-w>h")
    t.eq({ parent, 2 }, { api.nvim_get_current_win(), selected_row() })
    keys("j")
    t.eq(3, selected_row())
  end,

  [":edit! redraws the notebook and :bdelete detaches it"] = function()
    local program = attach()
    local nb = program.ui
    local lines = api.nvim_buf_get_lines(nb.buf, 0, -1, false)
    vim.cmd("edit!")
    vim.wait(100, function() return #api.nvim_buf_get_lines(nb.buf, 0, -1, false) > 1 end, 5)
    t.eq({ lines, "acwrite", "marimo-notebook", false }, { api.nvim_buf_get_lines(nb.buf, 0, -1, false), vim.bo[nb.buf].buftype, vim.bo[nb.buf].filetype, program.stopped })
    vim.cmd("bdelete")
    vim.wait(100, function() return program.stopped end, 5)
    t.eq({ true, false }, { program.stopped, api.nvim_buf_is_valid(nb.buf) })
  end,

  ["switching to the alternate buffer and back keeps the notebook attached"] = function()
    local program = attach()
    local nb = program.ui
    local alt = api.nvim_create_buf(true, false)
    api.nvim_set_current_buf(alt)
    api.nvim_set_current_buf(nb.buf)
    keys("<leader>mm<C-^>")
    vim.wait(10)
    t.eq({ alt, false }, { api.nvim_get_current_buf(), program.stopped })
    keys("<C-^>")
    t.eq(nb.buf, api.nvim_get_current_buf())
    t.eq("a", nb.selected)
  end,

  ["the minimap follows host revisions and keeps the selected cell through a reorder"] = function()
    local program = attach()
    local nb = program.ui
    keys("j<leader>mm<C-w>l")
    local function publish(event)
      program:dispatch(Msg.received_events({ event }))
      program:render()
    end
    local analysis = { document_etag = "d1", cells = {
      a = { defs = { "x" }, refs = {}, diagnostics = {} },
      b = { defs = { "y", "z" }, refs = { "x" }, parents = { "a" }, diagnostics = {} },
      c = { defs = {}, refs = { "z" }, diagnostics = {} },
    } }
    publish(t.event("analysis", analysis))
    local function labels() return api.nvim_buf_get_lines(0, 0, -1, false) end
    t.eq({ "x", "y, z", "z" }, labels())
    publish(t.event("document", t.document({ "b", "c", "a" }, 2)))
    t.eq({ "y = x + 1", "z", "x = 1" }, labels(), "out-of-date definitions disappear")
    t.eq({ "b", 1 }, { nb.selected, vim.fn.line(".") })
    publish(t.event("document", t.document({ "c", "a" }, 3)))
    t.eq({ "z", "x = 1" }, labels())
    keys("f")
    t.eq({ nb.buf, "c" }, { api.nvim_get_current_buf(), nb.selected })
    local buf = nb.minimap.buf
    nb:close()
    assert(vim.wait(500, function() return not api.nvim_buf_is_valid(buf) end))
  end,

  ["a Markdown cell using only mo has a small dot, even before a kernel starts"] = function()
    local program = attach()
    program:dispatch(Msg.received_events({
      t.event("cell", t.cell("a", "import asyncio, math\nimport marimo as mo  # notebook UI", 2)),
      t.event("cell", t.cell("b", 'mo.md(\n    r"""\n    # Results\n    More text.\n    """\n)', 2)),
      t.event("cell", t.cell("c", "answer = 42", 2)),
      t.event("analysis", { document_etag = "d1", cells = {
        a = { defs = { "asyncio", "math", "mo" }, refs = {}, diagnostics = {} },
        b = { defs = {}, parents = { "a" }, refs = { "mo" }, diagnostics = {} },
        c = { defs = { "answer" }, refs = {}, diagnostics = {} },
      } }),
    }))
    program:render()
    keys("j<leader>mm")
    local buf = program.ui.minimap.buf
    t.eq({ "import asyncio, math", "# Results", "answer" }, api.nvim_buf_get_lines(buf, 0, -1, false))
    local ns = api.nvim_get_namespaces()["marimo-minimap"]
    local dots = {}
    for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      dots[#dots + 1] = mark[4].virt_text[2][1]
    end
    t.eq({ "·", "·", "●" }, dots)
  end,

  ["minimap paths keep the selection color as they pass muted and failed cells"] = function()
    local program = attach()
    keys("2j<leader>mm<C-w>l")
    local ns = api.nvim_get_namespaces()["marimo-minimap"]
    local accent, muted, err = "MarimoMinimapAccent", "MarimoMinimapMuted", "MarimoMinimapError"
    -- a → c → b, so the path from c to a passes the failed cell b.
    program:dispatch(Msg.received_events({ t.event("analysis", { document_etag = "d1", cells = {
      a = { defs = { "unused", "z" }, refs = {}, diagnostics = {} },
      b = { defs = {}, refs = { "y" }, parents = { "c" }, diagnostics = { { severity = "error", message = "Failed" } } },
      c = { defs = { "y" }, refs = { "z" }, parents = { "a" }, diagnostics = {} },
    } }) }))
    program:render()
    local function colors(row)
      local mark = api.nvim_buf_get_extmarks(0, ns, { row - 1, 0 }, { row - 1, -1 }, { details = true, type = "virt_text" })[1][4]
      return { path = mark.virt_text[1][2], node = mark.virt_text[2][2], label = mark.hl_group, tint = mark.line_hl_group }
    end
    t.eq({ path = accent, node = accent, label = muted }, colors(1))
    t.eq({ path = accent, node = err, label = err }, colors(2))
    t.eq({ path = accent, node = accent, tint = "MarimoMinimapSelected" }, colors(3))
    vim.cmd.redraw()
    local function attr(row, col)
      local pos = vim.fn.screenpos(api.nvim_get_current_win(), row, col)
      return vim.fn.screenattr(pos.row, pos.curscol)
    end
    assert(attr(1, 9) ~= attr(1, 1), "the used definition stands out from the unused name")
    keys("k")
    vim.cmd.doautocmd("CursorMoved")
    t.eq({ path = err, node = err, label = err, tint = "MarimoMinimapSelected" }, colors(2))
    t.eq(muted, colors(1).node, "an indirect input and its whisker share the muted color")
    keys("<CR>")
    t.eq("Normal", colors(1).node, "the overview gives connected dots the foreground color")
    t.eq(nil, colors(2).tint, "the overview clears the selected row")
  end,

  ["MarimoHelp lists the installed commands and mappings for each notebook buffer"] = function()
    local nb = attach().ui
    local function help()
      vim.cmd.MarimoHelp()
      local lines = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
      keys("q")
      return lines
    end
    vim.keymap.del("n", "dd", { buffer = nb.buf })
    local overview = help()
    assert(overview:find(":MarimoAdd", 1, true))
    assert(overview:find(":MarimoDuplicate", 1, true))
    t.eq("", vim.fn.maparg("<LocalLeader>a", "n"))
    t.eq("", vim.fn.maparg("<LocalLeader>d", "n"))
    assert(overview:match("Yank the cell%s+yy"))
    assert(not overview:match("Delete the cell%s+dd"))
    keys("<CR>")
    local cell = help()
    assert(cell:find(":MarimoNotebook", 1, true))
    assert(cell:match("Run cells%s+:MarimoRun"))
    assert(cell:match("Down a notebook line%s+j"))
    assert(not cell:find(":MarimoAdd", 1, true))
    keys("<leader>mm<C-w>l")
    local sidebar = help()
    assert(sidebar:find(":MarimoMinimap", 1, true))
    assert(sidebar:match("Run cells%s+:MarimoRun"))
    assert(sidebar:match("Return to the previewed cell%s+f"))
  end,

  ["a cell re-entered from below is shown from its first line"] = function()
    local nb = attach().ui
    keys("<CR>") -- cell a
    keys("j") -- into cell b, at its first line
    keys("jj") -- its last line
    keys("j") -- into cell c, a one-line window
    t.eq("c", nb.float.id)
    keys("k") -- back up into cell b, at its last line
    t.eq({ "b", 3 }, { nb.float.id, api.nvim_win_get_cursor(nb.float.win)[1] })
    t.eq({ 3, 1 }, { api.nvim_win_get_height(nb.float.win), topline(nb.float.win) }, "all three lines are visible")
  end,

  ["an image is drawn under its cell, cropped to what is on screen, and swapped without a gap"] = function()
    local images = require("marimo.ui.images")
    local real, log = images.terminal, {}
    images.terminal = {
      transmit = function(id) log[#log + 1] = { "transmit", id } end,
      place = function(id, at, crop) log[#log + 1] = { "place", id, at, crop } end,
      delete = function(id) log[#log + 1] = { "delete", id } end,
    }
    images.supported = true
    local program = attach()
    local nb = program.ui
    --- Draw, then sync the images as the redraw would on the next tick.
    local function draw()
      log = {}
      program:render()
      images.sync(nb)
    end
    local function show(png)
      program:dispatch(Msg.received_events(t.result("a", "x = 1", { mimetype = "image/png", data = png })))
      draw()
    end
    local function kinds() return vim.tbl_map(function(entry) return entry[1] end, log) end

    show(t.png(640, 480))
    local span = nb.frame.by_id.a
    local win = nb:window()
    local edge = vim.fn.screenpos(win, span.bottom, 1).row
    local id = log[1][2]
    t.eq({ "transmit", "place" }, kinds())
    local rows = 14 -- the height cap for a 640 × 480 image in this window
    t.eq({ edge + 1, rows }, { log[2][3].row, log[2][3].rows })
    t.eq(nil, log[2][4], "the whole picture, so nothing is cropped")
    -- The next cell's frame starts below the reserved rows and the gap line.
    t.eq(edge + rows + 2, vim.fn.screenpos(win, nb.frame.by_id.b.header, 1).row)

    -- Redrawing with nothing moved sends the terminal nothing.
    nb:reselect()
    draw()
    t.eq({}, log)

    -- Scrolled so the frame's bottom edge is off the top and 5 output rows remain.
    api.nvim_win_set_cursor(win, { span.last, 0 })
    vim.fn.winrestview({ topline = span.last - 5 })
    draw()
    local info = vim.fn.getwininfo(win)[1]
    t.eq({ info.winrow, 5 }, { log[1][3].row, log[1][3].rows })
    t.eq({ y = math.floor(480 * (rows - 5) / rows), h = math.floor(480 * 5 / rows), w = 640 }, log[1][4], "the bottom five rows of the picture")

    -- A new picture is sent and placed before the old one is removed.
    show(t.png(800, 600))
    t.eq({ "transmit", "place", "delete" }, kinds())
    t.eq(id, log[3][2])

    -- Scrolled away entirely, nothing is left on screen.
    vim.cmd("normal! Gzt")
    draw()
    t.eq({ "delete" }, kinds())

    -- Narrowing the window fits more source pixels into the same two screen rows.
    vim.cmd("5split")
    vim.cmd("normal! ggzt")
    local short_win = api.nvim_get_current_win()
    show(t.png(240, 100))
    local before = log[2]
    vim.cmd("rightbelow vertical 38new")
    api.nvim_set_current_win(short_win)
    draw()
    images.terminal, images.supported = real, false
    t.eq({ "place" }, kinds())
    local after = log[1]
    t.eq({ before[2], before[3].row, before[3].rows }, { after[2], after[3].row, after[3].rows })
    assert(after[4].h > before[4].h)
  end,

  ["scrolling a pair of images crops each against its own output rows"] = function()
    local images = require("marimo.ui.images")
    local real, placements = images.terminal, {}
    images.terminal = {
      transmit = function() end,
      place = function(id, at) placements[id] = at end,
      delete = function(id) placements[id] = nil end,
    }
    images.supported = true
    local ok, err = pcall(function()
      local program = attach()
      local png = { mimetype = "image/png", data = t.png(500, 80) }
      local bundle = { mimetype = "application/vnd.marimo+mimebundle", data = vim.json.encode({ ["image/png"] = "data:image/png;base64," .. png.data }) }
      local events = t.result("a", "x = 1", bundle)
      events[#events + 1] = t.event("console", { id = "plot", execution_id = "e-a", seq = 0, content = { kind = "media", media = png } })
      events[#events + 1] = t.event("console", { id = "text", execution_id = "e-a", seq = 1, content = { kind = "text", stream = "stdout", text = "between" } })
      program:dispatch(Msg.received_events(events))
      program:render()
      local nb = program.ui
      images.sync(nb)
      local ids = vim.tbl_keys(placements)
      table.sort(ids, function(a, b) return placements[a].row < placements[b].row end)
      local first, second = unpack(ids)
      local height = placements[first].total
      t.eq(height + 1, placements[second].row - placements[first].row, "identical PNGs have separate placements")

      local gap = nb.frame.by_id.a.last
      api.nvim_win_set_cursor(nb:window(), { gap, 0 })
      vim.fn.winrestview({ topline = gap - height - 2 })
      vim.cmd.redraw()
      images.sync(nb)
      t.eq({ height - 1, 1, 0, height }, { placements[first].skip, placements[first].rows, placements[second].skip, placements[second].rows })

      vim.fn.winrestview({ topline = gap - height })
      vim.cmd.redraw()
      images.sync(nb)
      t.eq(nil, placements[first])
      t.eq(height, placements[second].rows)
    end)
    images.terminal, images.supported = real, false
    assert(ok, err)
  end,

  ["a redraw places the image and an unfocused hover hides it until dismissed"] = function()
    local program = attach()
    local images = require("marimo.ui.images")
    local real, at = images.terminal, nil
    images.terminal = {
      transmit = function() end,
      place = function(_, placement) at = placement end,
      delete = function() at = nil end,
    }
    images.supported = true
    program:dispatch(Msg.received_events(t.result("a", "x = 1", { mimetype = "image/png", data = t.png(640, 480) })))
    program:render()
    vim.cmd.redraw()
    assert(vim.wait(200, function() return at ~= nil end), "redraw places the image")
    keys("<CR>")
    local function popup(row)
      return api.nvim_open_win(api.nvim_create_buf(false, true), false, {
        relative = "editor", row = row, col = at.col - 1, width = 8, height = 1, border = "rounded",
      })
    end
    local above = popup(0)
    -- Only the bottom border reaches the first row of the image.
    local hover = popup(at.row - 3)
    local hidden = vim.wait(200, function() return at == nil end)
    api.nvim_win_close(hover, true)
    local restored = vim.wait(200, function() return at ~= nil end)
    api.nvim_win_close(above, true)
    images.terminal, images.supported = real, false
    assert(hidden, "the hover border hides the image")
    assert(restored, "the image returns with the other popup still open")
  end,

  ["editing in a second tab keeps the image in place, and terminal focus restores it"] = function()
    local images = require("marimo.ui.images")
    local real, log = images.terminal, {}
    images.terminal = {
      transmit = function() log[#log + 1] = "transmit" end,
      place = function() log[#log + 1] = "place" end,
      delete = function() log[#log + 1] = "delete" end,
    }
    images.supported = true
    local program = attach()
    vim.cmd("tab split")
    program:dispatch(Msg.received_events(t.result("a", "x = 1", { mimetype = "image/png", data = t.png(640, 480) })))
    program:render()
    images.sync(program.ui)
    t.eq({ "transmit", "place" }, log)
    log = {}
    keys("<CR>")
    images.sync(program.ui)
    keys("<Esc>")
    images.sync(program.ui)
    local editor_changes = log
    log = {}
    api.nvim_exec_autocmds("FocusGained", {})
    vim.wait(100, function() return #log >= 3 end)
    images.terminal, images.supported = real, false
    t.eq({}, editor_changes, "entering and leaving the editor keeps the same image placement")
    t.eq({ "delete", "transmit", "place" }, log)
  end,

  ["without image support the cell says an image is there"] = function()
    local images = require("marimo.ui.images")
    images.supported = false
    local program = attach()
    local nb = program.ui
    program:dispatch(Msg.received_events(t.result("a", "x = 1", { mimetype = "image/png", data = t.png(640, 480) })))
    program:render()
    local bottom = nb.frame.by_id.a.bottom
    t.eq({ "  ‹image›  :MarimoOpen" }, api.nvim_buf_get_lines(nb.buf, bottom, bottom + 1, false))
  end,

  ["a MIME bundle tries JPEG before WebP and reuses the converted image on redraw"] = function()
    local images = require("marimo.ui.images")
    local system, executable, supported = vim.system, vim.fn.executable, images.supported
    local conversion_inputs = {}
    local has_magick = true
    local png = t.png(20, 8)
    images.supported = true
    vim.fn.executable = function(cmd)
      if cmd == "magick" then return has_magick and 1 or 0 end
      return executable(cmd)
    end
    vim.system = function(cmd, opts, on_exit)
      if cmd[1] ~= "magick" then return system(cmd, opts, on_exit) end
      conversion_inputs[#conversion_inputs + 1] = opts.stdin
      on_exit(opts.stdin == "jpeg" and { code = 1 } or { code = 0, stdout = vim.base64.decode(png) })
    end
    local ok, err = pcall(function()
      local program = attach()
      local nb = program.ui
      local bundle = {
        ["image/jpeg"] = vim.base64.encode("jpeg"),
        ["image/webp"] = "data:image/webp;base64," .. vim.base64.encode("webp"),
        ["text/plain"] = "plot",
      }
      local function show_bundle()
        local media = { mimetype = "application/vnd.marimo+mimebundle", data = vim.json.encode(bundle) }
        program:dispatch(Msg.received_events(t.result("a", "x = 1", media)))
        program:render()
      end
      show_bundle()
      program:render()
      t.eq({ "jpeg" }, conversion_inputs, "a redraw waits for the JPEG conversion")
      assert(vim.wait(1000, function() return #nb.frame.by_id.a.output.pictures == 1 end))
      program:render()
      t.eq(png, nb.frame.by_id.a.output.pictures[1].png)

      bundle["image/png"] = png
      show_bundle()
      t.eq(png, nb.frame.by_id.a.output.pictures[1].png)

      has_magick, bundle["image/png"] = false, nil
      show_bundle()
      local span = nb.frame.by_id.a
      t.eq({ "  plot" }, api.nvim_buf_get_lines(nb.buf, span.bottom, span.last - 1, false))
      t.eq({ "jpeg", "webp" }, conversion_inputs, "each image is converted at most once")
    end)
    vim.system, vim.fn.executable, images.supported = system, executable, supported
    assert(ok, err)
  end,

  ["a notebook can be attached again after its buffer was wiped as the only buffer"] = function()
    local first = attach()
    keys("<CR>") -- with the cell editor open
    vim.cmd("silent! %bwipeout!")
    local second = attach() -- must not fail on the leftover buffer's name
    t.eq({ "", "x = 1", "", "" }, vim.list_slice(api.nvim_buf_get_lines(second.ui.buf, 0, -1, false), 1, 4))
    assert(first ~= second)
  end,

  ["typing in a cell is mirrored in the notebook and reaches the draft"] = function()
    local program = attach()
    local nb = program.ui
    keys("<CR>")
    api.nvim_buf_set_lines(0, 0, 1, false, { "x = 2" })
    t.eq("x = 2", program.model.drafts.a.text)
    program:render()
    t.eq("x = 2", api.nvim_buf_get_lines(nb.buf, 1, 2, false)[1])
    t.eq(true, vim.bo[nb.buf].modified)
  end,

  [":w! in a cell keeps its draft over the host's change, and :w does not"] = function()
    local program = attach()
    local sent = {}
    client.request = function(_, request, reply)
      sent[#sent + 1] = request
      local version = 2 + #sent
      local cells = {}
      for _, change in ipairs(request.body.changes or {}) do
        cells[change.cell.id] = { etag = change.cell.id .. "-" .. version, version = version, code_fingerprint = "fp" }
      end
      local document = t.document({ "a", "b", "c" }, version, request.op ~= "notebook.save")
      vim.schedule(function() reply({ ok = true, status = 200, data = { document = document, cells = cells } }) end)
    end
    keys("<CR>")
    api.nvim_buf_set_lines(0, 0, 1, false, { "x = 7" })
    program:dispatch(Msg.received_events({ t.event("cell", t.cell("a", "x = 9", 2)), t.event("document", t.document({ "a", "b", "c" }, 2, false)) }))
    t.eq(false, pcall(vim.cmd, "silent write"), "the write reports the conflict as an error")
    t.eq({ "notebook.save" }, vim.tbl_map(function(request) return request.op end, sent), "the draft stays behind")
    t.eq({ "x = 7", true }, { api.nvim_buf_get_lines(0, 0, 1, false)[1], vim.bo.modified })
    vim.cmd("silent write!")
    t.eq("notebook.edit", sent[2].op)
    t.eq({ "a-2", "x = 7" }, { sent[2].body.changes[1].base_etag, sent[2].body.changes[1].cell.code })
  end,

  ["a pause while still in Insert mode sends what was typed"] = function()
    local editor = require("marimo.ui.editor")
    local pause_ms = editor.pause_ms
    editor.pause_ms = 10
    attach()
    local sent = {}
    client.request = function(_, request) sent[#sent + 1] = request end
    keys("<CR>")
    local mode
    vim.keymap.set("i", "<F5>", function() -- pause without leaving Insert mode
      vim.wait(500, function() return #sent > 0 end)
      mode = vim.fn.mode()
    end, { buffer = true })
    keys("Ax<F5>")
    editor.pause_ms = pause_ms
    t.eq({ "i", "notebook.edit", "x = 1x" }, { mode, sent[1] and sent[1].op, sent[1] and sent[1].body.changes[1].cell.code })
  end,

  ["a host change to a cell in Insert mode lands after it, as an undo step of its own"] = function()
    local program = attach()
    keys("j")
    keys("<CR>")
    local during
    vim.keymap.set("i", "<F5>", function()
      program:dispatch(Msg.received_events({ t.event("cell", t.cell("b", "y = x + 100\nz = y * 2\ny", 2)), t.event("document", t.document({ "a", "b", "c" }, 2)) }))
      during = api.nvim_buf_get_lines(0, 0, -1, false)
    end, { buffer = true })
    keys("GA  # mine<F5>")
    t.eq({ "y = x + 1", "z = y * 2", "y  # mine" }, during, "nothing is written under the cursor")
    vim.wait(200, function() return program.model.typing == nil end)
    t.eq({ "y = x + 100", "z = y * 2", "y  # mine" }, api.nvim_buf_get_lines(0, 0, -1, false))
    keys("u")
    t.eq({ "y = x + 1", "z = y * 2", "y  # mine" }, api.nvim_buf_get_lines(0, 0, -1, false), "undo takes back the host's change alone")
    keys("u")
    t.eq({ "y = x + 1", "z = y * 2", "y" }, api.nvim_buf_get_lines(0, 0, -1, false), "and then the typing")
  end,

  ["a cell another client changed says so on its top edge until the cursor has been and gone"] = function()
    local program = attach()
    local nb = program.ui
    local function labels()
      local span = nb.frame.by_id.b
      return vim.tbl_map(function(chunk) return chunk[1] end, vim.list_slice((nb:top_edge(span, 40, "Edge")), 2))
    end
    program:dispatch(Msg.received_events({ t.event("cell", t.cell("b", "y = x + 100\nz = y * 2\ny", 2)), t.event("document", t.document({ "a", "b", "c" }, 2)) }))
    program:render()
    t.eq({ "changed", " ─╮" }, labels())
    keys("j") -- onto the cell
    program:render()
    t.eq({ "changed", "  ", "▶ Run", " ─╮" }, labels())
    keys("j") -- and off it
    program:render()
    t.eq({}, labels())
  end,

  ["cell headers time the current execution even while showing its predecessor's output"] = function()
    local program = attach()
    local nb = program.ui
    local function labels(width)
      return vim.tbl_map(function(chunk) return { chunk[1], chunk[2] } end,
        vim.list_slice((nb:top_edge(nb.frame.by_id.a, width, "Edge")), 2))
    end
    local events = t.result("a", "x = 1", { mimetype = "text/plain", data = "1" })
    local state = events[2].data.execution.state
    state.started_at = "2026-12-06T23:59:59.950Z"
    state.completed_at = "2026-12-06T19:00:00.034-05:00"
    local cell = t.cell("a", "x = 1", 2)
    cell.name = "load_data"
    events[#events + 1] = t.event("cell", cell)
    program:dispatch(Msg.received_events(events))
    program:render()
    local header = labels(40)
    t.eq({ { "load_data", "MarimoCellName" }, { "84ms", "Comment" }, { "▶ Run", "MarimoRun" } },
      { header[1], header[3], header[5] })
    t.eq({ "▶ Run", "MarimoRun" }, labels(12)[1], "the run button fits before the timer in a narrow split")
    keys("j")
    t.eq({ " ─╮", "Edge" }, labels(40)[4], "the unfocused header ends after the duration")
    keys("k")

    local next_run = { id = "new", cell_id = "a", runtime_id = "r1", state = { status = "queued" } }
    local function draw()
      program:dispatch(Msg.received_events({ t.event("execution", next_run) }))
      program:render()
      return labels(40)[3] -- the first label after the name
    end
    t.eq({ "▶ Run", "MarimoRun" }, draw(), "queue time is excluded")
    next_run.state = { status = "running", started_at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 2) }
    local running = draw()
    assert(running[1]:match("^running %d+%.%ds$") and running[2] == "DiagnosticInfo")
    next_run.state = { status = "completed", outcome = { kind = "succeeded" }, depends_on = {} }
    next_run.created_at = "2"
    t.eq({ "▶ Run", "MarimoRun" }, draw(), "completion without timestamps clears the live timer")
  end,

  ["renaming uses the selected cell and preserves its source and LSP rename mapping"] = function()
    local program = attach()
    local nb = program.ui
    local host = t.host(program, client, { "a", "b", "c" })
    local original, answer = vim.ui.input, nil
    local default
    vim.ui.input = function(opts, cb) default, answer = opts.default, cb end
    local ok, err = pcall(function()
      keys("<leader>mm<C-w>l<leader>rn")
      t.eq("_", default, "rename works in the minimap before opening a Python buffer")
      answer(nil)
      default = nil
      keys("q<leader>rn")
      t.eq("_", default)
      keys("j") -- the prompt still belongs to cell a
      answer("load_data")
      local change = host.requests[1].body.changes[1]
      t.eq({ "replace_cell", "a-1", "a", "load_data", "x = 1" },
        { change.kind, change.base_etag, change.cell.id, change.cell.name, change.cell.code })
      t.eq("load_data", nb.frame.cells.a.name)
      keys("u")
      t.eq("_", nb.frame.cells.a.name)
      keys("<C-r>")
      keys("gg<leader>mm<CR>")
      local cell_buf = api.nvim_get_current_buf()
      -- User configs often install their rename key when a server attaches.
      vim.keymap.set("n", "<F2>", vim.lsp.buf.rename, { buffer = cell_buf })
      api.nvim_exec_autocmds("LspAttach", { buffer = cell_buf })
      assert(vim.wait(1000, function()
        return api.nvim_buf_call(nb.buf, function() return vim.fn.maparg("<F2>", "n") end) == "<Cmd>MarimoRename<CR>"
      end))
      keys("<Esc><C-w>l<F2>")
      t.eq("load_data", default)
      answer(nil)
      t.eq(3, #host.requests)
      keys("f<CR>")
      t.eq(vim.lsp.buf.rename, vim.fn.maparg("<F2>", "n", false, true).callback)
      vim.cmd.MarimoRename("_")
      t.eq("_", nb.frame.cells.a.name)
    end)
    vim.ui.input = original
    assert(ok, err)
  end,

  ["cell rename respects an existing leader mapping"] = function()
    local calls = 0
    vim.keymap.set("n", "<leader>rn", function() calls = calls + 1 end)
    local ok, err = pcall(function()
      attach()
      keys("<leader>rn<leader>mm<C-w>l<leader>rn")
      t.eq(2, calls)
      t.eq("<Cmd>MarimoRename<CR>", vim.fn.maparg("grn", "n"))
    end)
    vim.keymap.del("n", "<leader>rn")
    assert(ok, err)
  end,

  ["the kernel status stays at the bottom of the notebook while editing cells"] = function()
    local program = attach()
    local parent = api.nvim_get_current_win()
    local function shows(win, label)
      local text = statusline(win)
      assert(text:find("demo.py " .. label, 1, true), text)
    end
    shows(parent, "○ No kernel")
    keys("<CR>")
    local cell = api.nvim_get_current_win()
    t.eq(0, vim.fn.getwininfo(cell)[1].status_height)
    keys("j")
    t.eq(0, vim.fn.getwininfo(cell)[1].status_height)
    program:dispatch(runtime_event("ready"))
    program:render()
    shows(parent, "● Ready")
    program:dispatch(Msg.received_events({ t.event("runtime", { id = "r1", state = { status = "ended", outcome = { kind = "stopped" } } }) }))
    program:render()
    shows(parent, "○ No kernel")
    program:dispatch(Msg.lost_connection())
    program:render()
    shows(parent, "… Reconnecting")
    keys("<Esc>")
    vim.cmd("split")
    shows(api.nvim_get_current_win(), "… Reconnecting")
    vim.cmd.enew()
    t.eq(vim.go.statusline, vim.wo.statusline, "an ordinary buffer inherits Neovim's statusline")
    shows(parent, "… Reconnecting")
  end,

  ["a focused cell supplies the global statusline without adding a row"] = function()
    local original = vim.o.laststatus
    local ok, err = pcall(function()
      vim.o.laststatus = 3
      attach()
      keys("<CR>")
      local cell = api.nvim_get_current_win()
      local line = statusline(cell)
      assert(line:find("demo.py ○ No kernel", 1, true), line)
      t.eq(0, vim.fn.getwininfo(cell)[1].status_height)
      vim.o.laststatus = 2
      t.eq(0, vim.fn.getwininfo(cell)[1].status_height)
    end)
    vim.o.laststatus = original
    assert(ok, err)
  end,

  ["a custom statusline can display the kernel state with its own layout"] = function()
    local original = vim.go.statusline
    local custom = "CUSTOM%=%{get(b:, 'marimo_kernel_status', '')}"
    vim.go.statusline = custom
    local ok, err = pcall(function()
      local program = attach()
      local parent = api.nvim_get_current_win()
      keys("<CR>")
      t.eq(0, vim.fn.getwininfo(api.nvim_get_current_win())[1].status_height)
      program:dispatch(runtime_event("ready"))
      program:render()
      local line = statusline(parent)
      assert(line:match("^CUSTOM%s*● Ready$"), line)
    end)
    vim.go.statusline = original
    assert(ok, err)
  end,

  ["runtime commands in the notebook and its cells address the attached notebook"] = function()
    local program = attach()
    local requests = {}
    client.request = function(host, request)
      t.eq(program.model.book.host, host)
      t.eq({ notebook_id = program.model.book.id }, request.params)
      requests[#requests + 1] = { request.op, request.body }
    end
    local function lifecycle()
      vim.cmd.MarimoStart()
      vim.cmd.MarimoRestart()
      vim.cmd.MarimoStop()
    end
    lifecycle()
    keys("<CR>")
    lifecycle()
    local expected = { { "runtime.start", vim.empty_dict() }, { "runtime.restart" }, { "runtime.stop" } }
    t.eq(vim.list_extend(vim.deepcopy(expected), expected), requests)
    t.eq(nil, api.nvim_get_commands({}).MarimoStart)
  end,

  ["cancel targets the run shown for the selected cell across views and redraws"] = function()
    local program = attach()
    local nb = program.ui
    local function run(id, cell, state)
      return t.event("run", { id = id, runtime_id = "r1", origin = { kind = "cells", cell_ids = { cell } }, state = state })
    end
    program:dispatch(Msg.received_events({
      run("first", "a", { status = "running" }), run("second", "b", { status = "queued" }),
    }))
    program:render()
    local targets = {}
    client.request = function(_, request, reply)
      t.eq("runtime.cancel", request.op)
      t.eq(nil, request.body)
      targets[#targets + 1] = request.params.run_id
      reply({ ok = true })
    end
    nb:select("b", nb:window())
    vim.cmd.MarimoCancel()
    program:render()
    t.eq("second", nb.frame.cells.b.pending_run_id, "the acknowledgement leaves the outcome to the stream")

    keys("<CR>")
    program:dispatch(Msg.received_events({
      run("second", "b", { status = "completed", outcome = { kind = "cancelled" } }),
      run("successor", "b", { status = "queued" }),
    }))
    vim.cmd.MarimoCancel() -- the cell editor still shows the previous frame
    program:render()
    t.eq("successor", nb.frame.cells.b.pending_run_id)
    keys("<Esc>")
    vim.cmd.MarimoMinimap()
    keys("<C-w>lgg")
    vim.cmd.MarimoCancel()
    t.eq({ "second", "second", "first" }, targets)
  end,

  ["kernel startup updates one Neovim progress message and leaves cell headers clear"] = function()
    local program = attach()
    local nb = program.ui
    local events = {}
    local autocmd = api.nvim_create_autocmd("Progress", { pattern = "marimo", callback = function(ev)
      local data = ev.data
      events[#events + 1] = { data.id, data.status, data.text[1], data.title }
    end })
    local ok, err = pcall(function()
      client.request = function(_, request, reply)
        if request.op == "runtime.run" then reply({ ok = false, problem = { type = "urn:marimo:problem:no-runtime" } }) end
      end
      program:dispatch(Msg.invoked_run_cells({ "b" }, false))
      local starting = runtime_event("starting", "Preparing the environment")
      program:dispatch(starting)
      program:dispatch(starting)
      program:render()
      t.eq(1, #nb:top_edge(nb.frame.by_id.b, 60, "Edge"), "the waiting cell has a plain top edge")
      t.eq("○ preparing the environment", vim.b[nb.buf].marimo_status)
      keys("j<CR>")
      t.eq("[marimo ○ preparing the environment]", require("marimo").statusline())
      keys("<Esc>")
      local other = api.nvim_create_buf(false, true)
      t.eq("", api.nvim_buf_call(other, require("marimo").statusline))
      program:dispatch(runtime_event("ready"))
      local id = events[1][1]
      t.eq({
        { id, "running", "Starting kernel", "demo.py" },
        { id, "running", "Preparing the environment", "demo.py" },
        { id, "success", "Kernel ready", "demo.py" },
      }, events)
      program:dispatch(starting)
      assert(events[4][1] ~= id, "each startup gets a new progress ID")
      nb:close()
      vim.wait(500, function() return events[5] ~= nil end)
      t.eq({ events[4][1], "cancel", "Notebook detached", "demo.py" }, events[5])
    end)
    api.nvim_del_autocmd(autocmd)
    assert(ok, err)
  end,

  ["Fidget follows kernel startup when installed"] = function()
    local program = attach()
    local module = "fidget.progress.handle"
    local original, reports = package.loaded[module], {}
    package.loaded[module] = { create = function(opts)
      reports[#reports + 1] = opts
      return { report = function(_, change) reports[#reports + 1] = change end }
    end }
    local ok, err = pcall(function()
      program:dispatch(runtime_event("starting"))
      program:dispatch(runtime_event("starting", "Installing packages"))
      program:dispatch(runtime_event("ready"))
      t.eq({
        { title = "demo.py", message = "Starting kernel", lsp_client = { name = "marimo" } },
        { message = "Installing packages", done = false },
        { message = "Kernel ready", done = true },
      }, reports)
    end)
    package.loaded[module] = original
    assert(ok, err)
  end,

  ["marimo diagnostics follow the visible cell buffer and keep a preview on the notebook"] = function()
    local program = attach()
    local nb = program.ui
    local ns = require("marimo.ui.diagnostics").ns
    local function analysed(found)
      local cells = {}
      for _, id in ipairs({ "a", "b", "c" }) do
        cells[id] = { defs = {}, refs = {}, parents = {}, diagnostics = id == "b" and found or {} }
      end
      program:dispatch(Msg.received_events({ t.event("analysis", { notebook_id = "n1", document_etag = "d1", cells = cells }) }))
      program:render()
    end
    local function shown(buf)
      return vim.tbl_map(function(d) return { d.lnum, d.col, d.end_col, d.severity, d.message, d.source, d.code } end, vim.diagnostic.get(buf, { namespace = ns }))
    end
    local range = { start = { line = 1, character = 0 }, ["end"] = { line = 1, character = 1 } }
    analysed({ { kind = "multiple-definitions", message = "Multiple cells define z", severity = "error", source = "marimo", range = range, related = {} } })
    local first = nb.frame.by_id.b.first -- the row of the cell's first source line, from one
    t.eq({ { first, 0, 1, vim.diagnostic.severity.ERROR, "Multiple cells define z", "marimo", "multiple-definitions" } }, shown(nb.buf))
    t.eq("z = y * 2", api.nvim_buf_get_lines(nb.buf, first, first + 1, false)[1], "on the line the host meant")
    keys("j<CR>") -- into the cell
    program:render()
    t.eq({ { 1, 0, 1, vim.diagnostic.severity.ERROR, "Multiple cells define z", "marimo", "multiple-definitions" } }, shown(api.nvim_get_current_buf()))
    local cell = api.nvim_get_current_buf()
    t.eq({}, shown(nb.buf), "the notebook still draws the finding without listing it twice")
    local decorations = api.nvim_buf_get_extmarks(nb.buf, -1, { first, 0 }, { first, -1 }, { details = true })
    assert(vim.iter(decorations):any(function(mark) return mark[4].hl_group == "DiagnosticUnderlineError" end))
    keys("<Esc>")
    assert(vim.wait(500, function() return #shown(nb.buf) == 1 and #shown(cell) == 0 end))
    keys("<CR>")
    assert(vim.wait(500, function() return #shown(cell) == 1 and #shown(nb.buf) == 0 end))
    vim.cmd.tabnew()
    assert(vim.wait(500, function() return #shown(nb.buf) == 1 and #shown(cell) == 0 end))
    vim.cmd.tabclose()
    analysed({})
    t.eq({ {}, {} }, { shown(nb.buf), shown(cell) }, "and go when the host finds nothing")
    -- A cell removed on the host leaves its draft in a buffer; what was said of the cell goes.
    analysed({ { kind = "multiple-definitions", message = "Multiple cells define z", severity = "error", source = "marimo", range = range, related = {} } })
    t.eq(1, #shown(cell))
    program:dispatch(Msg.received_events({ { name = "cell.removed", data = { id = "b" } }, t.event("document", t.document({ "a", "c" }, 2)) }))
    program:render()
    t.eq({ true, {}, {} }, { api.nvim_buf_is_valid(cell), shown(cell), shown(nb.buf) })
  end,

  ["a failed run has a jumpable header and shows its traceback in the output"] = function()
    local program = attach()
    local nb = program.ui
    local events = t.result("b", "y = x + 1\nz = y * 2\ny", { mimetype = "text/plain", data = "" })
    local succeeded = vim.deepcopy(events[2])
    local range = { start = { line = 1, character = 4 }, ["end"] = { line = 1, character = 5 } }
    local failure = { kind = "exception", name = "ValueError", message = "bad value", severity = "error", source = "marimo", range = range }
    local trace = "Traceback (most recent call last):\n  File demo.py, line 2\nValueError: bad value"
    failure.traceback = { mimetype = "text/plain", data = trace }
    events[2].data.execution.state.outcome = { kind = "failed", error = failure }
    program:dispatch(Msg.received_events(events))
    program:render()
    local list = vim.diagnostic.get(nb.buf)
    t.eq(1, #list)
    local header = nb.frame.by_id.b.header
    t.eq({ "ValueError: bad value", header - 1, vim.diagnostic.severity.ERROR }, { list[1].message, list[1].lnum, list[1].severity })
    local display = vim.diagnostic.config(nil, list[1].namespace)
    t.eq({ false, false }, { display.virtual_text, display.virtual_lines })
    t.eq("MarimoCellBorderError", nb:edge("b"))
    keys("]d")
    program:render()
    t.eq({ header, "MarimoCellBorderErrorSelected" }, { api.nvim_win_get_cursor(0)[1], nb:edge("b") })
    local rows = nb.frame.by_id.b.output.rows
    t.eq("Traceback (most recent call last):", rows[1][2][1])
    t.eq({ "ValueError", "DiagnosticError" }, rows[#rows][2])
    t.eq(": bad value", rows[#rows][3][1])
    keys("<CR>")
    program:render()
    t.eq({}, vim.diagnostic.get(api.nvim_get_current_buf()))
    t.eq(1, #vim.diagnostic.get(nb.buf))
    keys("<Esc>")

    -- A host can stream the same highlighted traceback before it reports the outcome.
    local html = '<span class="codehilite"><div class="highlight"><pre><span></span><span class="gt">Traceback (most recent call last):</span>\n'
      .. '  File <span class="nb">demo.py</span>, line <span class="m">2</span>\n<span class="gr">ValueError</span>: bad value\n</pre></div>\n</span>'
    failure.traceback = { mimetype = "text/html", data = html }
    program:dispatch(Msg.received_events({ events[2], t.event("console", {
      id = "trace", execution_id = "e-b", seq = 1,
      content = { kind = "media", media = { mimetype = "application/vnd.marimo+traceback", data = html } },
    }) }))
    program:render()
    local span = nb.frame.by_id.b
    t.eq({ "  Traceback (most recent call last):", "    File demo.py, line 2", "  ValueError: bad value" },
      api.nvim_buf_get_lines(nb.buf, span.bottom, span.last - 1, false))
    local marks = api.nvim_buf_get_extmarks(nb.buf, api.nvim_get_namespaces()["marimo-view"], 0, -1, { details = true })
    assert(vim.iter(marks):any(function(mark) return mark[2] == span.bottom + 2 and mark[4].hl_group == "DiagnosticError" end))

    program:dispatch(Msg.received_events({ t.event("cell", t.cell("b", "y = 2", 2)) }))
    program:render()
    t.eq("MarimoCellBorderErrorSelected", nb:edge("b"))
    succeeded.data.execution.code_fingerprint = "fp:y = 2"
    program:dispatch(Msg.received_events({ succeeded }))
    program:render()
    t.eq({}, vim.diagnostic.get(nb.buf))
    t.eq("MarimoCellBorderSelected", nb:edge("b"))
  end,

  ["the complete traceback can be searched and yanked in the notebook"] = function()
    local program = attach()
    local frames = ('  File "notebook.py", line 5, in run\n    normalize(values)\n'):rep(400)
    local trace = '<pre><span class="gt">Traceback</span>\n' .. frames .. '<span class="gr">ValueError</span>: bad value</pre>'
    local events = t.result("a", "x = 1", { mimetype = "text/markdown", data = "**Running**" })
    events[2].data.execution.state.outcome = { kind = "failed", error = { name = "ValueError", message = "bad value", severity = "error", traceback = { mimetype = "text/html", data = trace } } }
    program:dispatch(Msg.received_events(events))
    program:render()
    local nb = program.ui
    local span = nb.frame.by_id.a
    t.eq(803, span.last - span.bottom - 1)
    local wo = vim.wo[0][0]
    wo.number, wo.relativenumber = true, true
    local function gutter(row)
      return vim.trim(api.nvim_eval_statusline(wo.statuscolumn, { use_statuscol_lnum = row }).str)
    end
    assert(vim.endswith(gutter(span.header), "╭─") and not gutter(span.header):match("%d"))
    t.eq("1 │", gutter(span.first))
    t.eq("╰─", gutter(span.bottom))
    for _, row in ipairs({ span.bottom + 1, span.last - 1, span.last }) do t.eq("", gutter(row)) end
    local next_cell = nb.frame.by_id.b
    t.eq("1 │", gutter(next_cell.first), "each cell starts at one even after a long traceback")
    api.nvim_win_set_cursor(0, { next_cell.first + 2, 0 })
    t.eq("2 │", gutter(next_cell.first), "relative numbers measure distance within the cell")
    t.eq("1 │", gutter(span.first), "another cell has its own numbering")
    api.nvim_win_set_cursor(0, { span.first, 0 })
    t.eq(span.last - 1, vim.fn.search("ValueError: bad value", "W"))
    keys("<Up>")
    t.eq(span.last - 2, vim.fn.line("."), "inside output the arrows visit individual lines")
    keys("<Down>")
    keys('"ayy')
    t.eq("  ValueError: bad value\n", vim.fn.getreg("a"))
    keys('Vk"ay')
    t.eq({ "      normalize(values)", "  ValueError: bad value" }, vim.fn.getreg("a", 1, true))
    t.eq(span.header, vim.diagnostic.get(nb.buf)[1].lnum + 1)
  end,

  ["line diagnostics in the overview include every message owned by a visible cell"] = function()
    local nb = attach().ui
    local parent = api.nvim_get_current_win()
    keys("j<CR>")
    vim.cmd.split()
    vim.diagnostic.set(api.nvim_create_namespace("test.cell-diagnostics"), nb.editors.b.buf, {
      { lnum = 1, col = 0, message = "First finding" },
      { lnum = 1, col = 4, message = "Second finding with details\non a second line" },
    })
    api.nvim_set_current_win(parent)
    api.nvim_win_set_cursor(parent, { nb.frame.by_id.b.first + 1, 0 })
    vim.cmd.MarimoDiagnostics()
    local popup = api.nvim_win_get_buf(vim.b.lsp_floating_preview)
    local shown = table.concat(api.nvim_buf_get_lines(popup, 0, -1, false), "\n")
    for _, part in ipairs({ "First finding", "Second finding with details", "on a second line" }) do
      assert(shown:find(part, 1, true), shown)
    end
  end,

  ["a stale cell's frame takes the stale colour, fainter when unfocused, once that has lasted"] = function()
    local notebook = require("marimo.ui.notebook")
    local delay = notebook.stale_delay_ms
    notebook.stale_delay_ms = 30
    local program = attach()
    local nb = program.ui
    local one = { mimetype = "text/plain", data = "1" }
    program:dispatch(Msg.received_events(t.result("a", "x = 1", one)))
    program:dispatch(Msg.received_events(t.result("b", "y = x + 1\nz = y * 2\ny", one)))
    program:render()
    t.eq({ "MarimoCellBorderSelected", "MarimoCellBorder" }, { nb:edge("a"), nb:edge("b") })
    program:dispatch(Msg.received_events({ t.event("cell", t.cell("a", "x = 2", 2)), t.event("cell", t.cell("b", "y = 2", 2)) }))
    program:render()
    t.eq({ "MarimoCellBorderSelected", "MarimoCellBorder" }, { nb:edge("a"), nb:edge("b") }, "not at once")
    vim.wait(500, function() return nb.stale.b end)
    notebook.stale_delay_ms = delay
    t.eq({ "MarimoCellBorderStaleSelected", "MarimoCellBorderStale" }, { nb:edge("a"), nb:edge("b") })
    local function fg(name) return api.nvim_get_hl(0, { name = name, link = false }).fg end
    assert(fg("MarimoCellBorderStale") and fg("MarimoCellBorderStale") ~= fg("MarimoCellBorderStaleSelected"), "the unfocused frame is a fainter colour")
    t.eq(fg("MarimoStale"), fg("MarimoCellBorderStaleSelected"))
  end,

  ["b and a create cells below and above in the overview and enter Insert mode"] = function()
    local program = attach()
    local nb = program.ui
    local host = t.host(program, client, { "a", "b", "c" })
    keys("bz = 5<Esc>")
    local id = host.order[2]
    t.eq({ 4, "a" }, { #host.order, host.order[1] })
    t.eq({ id, { "z = 5" } }, { nb.float and nb.float.id, api.nvim_buf_get_lines(0, 0, -1, false) })
    keys("<Esc>")
    keys("aq<Esc>")
    t.eq(nb.float.id, host.order[2], "a adds above")
    t.eq(id, host.order[3])
  end,

  ["o and O open source lines on either side of the notebook cursor"] = function()
    local nb = attach().ui
    keys("O")
    t.eq(nil, nb.float, "nothing above the first cell")
    keys("jo# before<Esc>")
    t.eq({ "# before", "y = x + 1", "z = y * 2", "y" }, api.nvim_buf_get_lines(0, 0, -1, false))
    keys("<Esc>jO# after<Esc>")
    t.eq({ "# before", "y = x + 1", "z = y * 2", "y", "# after" }, api.nvim_buf_get_lines(0, 0, -1, false))
    keys("<Esc>Go")
    t.eq(nil, nb.float, "nothing below the final output")
    keys("O# end<Esc>")
    t.eq({ "z", "# end" }, api.nvim_buf_get_lines(0, 0, -1, false))
    keys("u")
    t.eq({ "z" }, api.nvim_buf_get_lines(0, 0, -1, false), "one undo removes the new line and its text")
  end,

  ["o and O reuse the only line of an empty cell"] = function()
    local program = attach()
    program:dispatch(Msg.received_events({ t.event("cell", t.cell("b", "", 2)) }))
    program:render()
    keys("2ox<Esc>")
    t.eq({ "x" }, api.nvim_buf_get_lines(0, 0, -1, false))
    keys("u<Esc>jOy<Esc>")
    t.eq({ "y" }, api.nvim_buf_get_lines(0, 0, -1, false))
  end,

  ["a minimap search and Visual move reorder cells before opening a new cell for typing"] = function()
    local program = attach()
    local nb = program.ui
    local host = t.host(program, client, { "a", "b", "c" })
    keys("<leader>mm<C-w>l<CR>/^y<CR>Vj[e")
    local sidebar = nb.minimap
    t.eq({ "b", "c", "a" }, host.order)
    t.eq({ sidebar.win, false, "c", 2 }, { api.nvim_get_current_win(), sidebar.show_dependencies, nb.selected, vim.fn.line(".") })
    keys("u")
    t.eq({ "a", "b", "c" }, host.order, "one undo restores the whole block")
    keys("<C-r>oanswer = 42<Esc>")
    t.eq({ "b", "c", nb.float.id, "a" }, host.order)
    t.eq({ "answer = 42" }, api.nvim_buf_get_lines(0, 0, -1, false))
  end,

  ["minimap registers contain cell source and keep yanks apart from deletes"] = function()
    local program = attach()
    local nb = program.ui
    local host = t.host(program, client, { "a", "b", "c" })
    keys("<leader>mm<C-w>l2yyGdd")
    keys('"0P')
    local pasted_b = host.order[3]
    t.eq({ { "x = 1" }, { "y = x + 1", "z = y * 2", "y" } }, { nb.frame.by_id[host.order[2]].lines, nb.frame.by_id[host.order[3]].lines })
    keys('ggVj"ad')
    t.eq({ pasted_b, "b" }, host.order)
    t.eq("x = 1\nx = 1\n", vim.fn.getreg("a"))
    t.eq("z\n", vim.fn.getreg("2"))
    t.eq(nb.minimap.win, api.nvim_get_current_win())
  end,

  ["counted blank cells keep the cursor on the anchor before editing from the minimap"] = function()
    local program = attach()
    local nb = program.ui
    local host = t.host(program, client, { "a", "b", "c" })
    keys("<leader>mm<C-w>lj2[<Space>")
    t.eq({ 5, "a", "b", 4 }, { #host.order, host.order[1], nb.selected, vim.fn.line(".") })
    keys("u<C-r>")
    t.eq({ "b", 4 }, { nb.selected, vim.fn.line(".") }, "redo keeps the cursor on the original cell")
    keys("]<Space>ihello<Esc>")
    t.eq({ 6, "b", "c" }, { #host.order, nb.float.id, host.order[6] })
    t.eq("helloy = x + 1", api.nvim_get_current_line())
  end,

  ["dd deletes a cell without asking, u brings it back, and p pastes it"] = function()
    local program = attach()
    local nb = program.ui
    local host = t.host(program, client, { "a", "b", "c" })
    keys("j") -- cell b
    keys("dd")
    t.eq({ "a", "c" }, host.order)
    t.eq("y = x + 1\nz = y * 2\ny\n", vim.fn.getreg('"'), "its source is in the register, as with a line")
    keys("u")
    t.eq({ "a", "b", "c" }, host.order)
    t.eq({ "y = x + 1", "z = y * 2", "y" }, nb.frame.by_id.b.lines)
    keys("<C-r>")
    t.eq({ "a", "c" }, host.order)
    keys("P")
    t.eq({ 3, { "y = x + 1", "z = y * 2", "y" } }, { #host.order, nb.frame.by_id[host.order[2]].lines })
  end,

  ["counts and Visual selections take several cells, and pasting keeps them apart"] = function()
    local program = attach()
    local nb = program.ui
    local host = t.host(program, client, { "a", "b", "c" })
    keys("2yy")
    keys("G")
    keys("k") -- the last cell
    keys("p")
    t.eq(5, #host.order)
    t.eq({ { "x = 1" }, { "y = x + 1", "z = y * 2", "y" } }, { nb.frame.by_id[host.order[4]].lines, nb.frame.by_id[host.order[5]].lines })
    keys("gg")
    keys("Vjd") -- delete cells a and b
    t.eq(3, #host.order)
    t.eq("c", host.order[1])
    keys("u")
    t.eq({ "a", "b", "c" }, vim.list_slice(host.order, 1, 3))
    keys("gg")
    keys("2]e")
    t.eq({ "b", "c", "a" }, vim.list_slice(host.order, 1, 3))
    keys("[e")
    t.eq({ "b", "a", "c" }, vim.list_slice(host.order, 1, 3))
    vim.fn.setreg('"', "import os\nos.getcwd()")
    keys("p")
    t.eq({ "import os", "os.getcwd()" }, nb.frame.by_id[host.order[3]].lines, "plain text is pasted as one cell")
    local last = host.order[#host.order]
    keys("G[e")
    t.eq({ last, last }, { host.order[#host.order - 1], nb:current() }, "moving the last cell from below its output follows it")
  end,

  ["named registers keep their own cell boundaries"] = function()
    local program = attach()
    local host = t.host(program, client, { "a", "b", "c" })
    local function sources()
      return vim.tbl_map(function(id) return program.model.records.cell[id].code end, host.order)
    end
    local a, b, c = unpack(sources())
    keys('"a2yyjj"byy"ap')
    t.eq({ a, b, c, a, b }, sources())
    keys('ugg"Ayyjj"ap')
    t.eq({ a, b, c, a, b, a }, sources(), "uppercase appends to the named register")
  end,

  ["linewise selections cover whole cells even when crossing the anchor"] = function()
    local nb = attach().ui
    local a, b, c = unpack(nb.frame.spans)
    local function select(input, anchor, cursor)
      keys(input)
      t.eq({ "V", anchor, cursor }, { vim.fn.mode(), vim.fn.line("v"), vim.fn.line(".") })
    end
    api.nvim_win_set_cursor(0, { b.first + 1, 0 })
    select("V", b.bottom, b.header)
    select("9j", b.header, c.bottom)
    select("2k", b.bottom, a.header)
    select("j", b.bottom, b.header)
    keys("y")
    t.eq("y = x + 1\nz = y * 2\ny\n", vim.fn.getreg('"'))
    keys("ggVj<Esc>")
    t.eq(b.header, vim.fn.line("."))
    select("gv", a.header, b.bottom)
    keys("y<CR>")
    t.eq({ "b", 1 }, { nb.float.id, vim.fn.line(".") })
  end,

  ["leaving the editor with a window command closes it, and Enter opens it again"] = function()
    local nb = attach().ui
    keys("<CR>")
    local first = nb.float.win
    keys("<C-w>w")
    t.eq({ nil, false, nb.buf }, { nb.float, api.nvim_win_is_valid(first), api.nvim_get_current_buf() })
    keys("j")
    keys("<CR>")
    t.eq({ "b", api.nvim_get_current_win() }, { nb.float.id, nb.float.win })
  end,

  ["the editor window shows cells: another buffer put there goes to the notebook's window"] = function()
    local nb = attach().ui
    local parent = api.nvim_get_current_win()
    keys("<CR>")
    keys("j") -- on to the next cell, which the editor itself may show
    vim.wait(50, function() return false end, 5)
    t.eq({ "b", nb.editors.b.buf }, { nb.float.id, api.nvim_win_get_buf(nb.float.win) })
    -- As a jump to a definition in a file does it: the buffer, then the cursor.
    local other = api.nvim_create_buf(true, false)
    api.nvim_buf_set_lines(other, 0, -1, false, { "def f():", "    return 1" })
    local float = nb.float.win
    api.nvim_win_set_buf(float, other)
    api.nvim_win_set_cursor(float, { 2, 4 })
    vim.wait(1000, function() return nb.float == nil end, 5)
    t.eq({ nil, false, other, { 2, 4 }, parent }, { nb.float, api.nvim_win_is_valid(float), api.nvim_win_get_buf(parent), api.nvim_win_get_cursor(parent), api.nvim_get_current_win() })
    -- The notebook has left the screen for a definition. It is not detached, and Ctrl-O comes back
    -- to it, with the cell open again.
    vim.wait(100, function() return false end, 5)
    t.eq({ false, true }, { nb.program.stopped == true, api.nvim_buf_is_valid(nb.buf) })
    keys("<C-o>")
    vim.wait(1000, function() return nb.float ~= nil end, 5)
    t.eq({ nb.buf, "b", nb.editors.b.buf }, { api.nvim_win_get_buf(parent), nb.float and nb.float.id, api.nvim_get_current_buf() })
  end,

  ["a picker jump from the overview opens the cell at the diagnostic"] = function()
    local nb = attach().ui
    local parent = api.nvim_get_current_win()
    keys("j<CR>")
    local cell = api.nvim_get_current_buf()
    keys("<Esc>gg")
    vim.cmd("buffer " .. cell)
    api.nvim_win_set_cursor(parent, { 2, 4 })
    assert(vim.wait(500, function() return nb.float ~= nil end))
    t.eq(nb.buf, api.nvim_win_get_buf(parent))
    t.eq({ cell, { 2, 4 } }, { api.nvim_get_current_buf(), api.nvim_win_get_cursor(0) })
    keys("<Esc>")
    t.eq({ parent, "b" }, { api.nvim_get_current_win(), nb:current() })
  end,

  ["editing a search match uses its source position even in a previously opened cell"] = function()
    local nb = attach().ui
    keys("j<CR>G<Esc>gg")
    keys("/y \\* 2<CR><CR>")
    t.eq({ "b", { 2, 4 } }, { nb.float.id, api.nvim_win_get_cursor(0) })
    keys("G<Esc>gg")
    keys("/y \\* 2<CR>i!<Esc>")
    t.eq("z = !y * 2", api.nvim_get_current_line())
  end,

  ["choosing a notebook source location opens the cell in Normal mode"] = function()
    local nb = attach().ui
    local row = nb.frame.by_id.b.first + 1
    vim.fn.setloclist(0, { { bufnr = nb.buf, lnum = row, col = 5, text = "check y" } })
    vim.cmd.lopen()
    keys("<CR>")
    assert(vim.wait(500, function() return nb.float ~= nil end))
    t.eq({ "b", "n", { 2, 4 } }, { nb.float.id, vim.fn.mode(), api.nvim_win_get_cursor(0) })
    keys("<C-o>")
    assert(vim.wait(500, function() return nb.float == nil end))
    t.eq({ nb.buf, { 1, 0 } }, { api.nvim_get_current_buf(), api.nvim_win_get_cursor(0) })
  end,

  ["a jump from a cell to notebook source reuses the editor window"] = function()
    local nb = attach().ui
    keys("<CR>ll")
    local float = nb.float.win
    vim.cmd("normal! m'")
    api.nvim_win_set_buf(float, nb.buf)
    -- Telescope records the origin in the destination buffer before moving.
    vim.cmd("normal! m'")
    api.nvim_win_set_cursor(float, { nb.frame.by_id.b.first + 1, 4 })
    assert(vim.wait(500, function() return nb.float and nb.float.id == "b" end))
    t.eq({ float, { 2, 4 } }, { api.nvim_get_current_win(), api.nvim_win_get_cursor(0) })
    t.eq(nil, nb.away)
    keys("<C-o>")
    assert(vim.wait(500, function() return nb.float and nb.float.id == "a" end))
    t.eq({ float, { 1, 2 } }, { api.nvim_get_current_win(), api.nvim_win_get_cursor(0) })
  end,

  ["a buffer another window already shows leaves the editor's window all the same"] = function()
    local nb = attach().ui
    local other = api.nvim_create_buf(true, false)
    api.nvim_buf_set_lines(other, 0, -1, false, { "def f():", "    return 1" })
    vim.cmd("split")
    local beside = api.nvim_get_current_win()
    api.nvim_win_set_buf(beside, other) -- shown before the jump
    vim.cmd("wincmd p")
    local parent = api.nvim_get_current_win()
    keys("<CR>")
    local float = nb.float.win
    api.nvim_win_set_buf(float, other)
    vim.wait(1000, function() return nb.float == nil end, 5)
    t.eq({ nil, other, parent }, { nb.float, api.nvim_win_get_buf(parent), api.nvim_get_current_win() })
    api.nvim_win_close(beside, true)
  end,

  ["Ctrl-T comes back from a definition in a file to the cell, where the user was in it"] = function()
    local nb = attach().ui
    local parent = api.nvim_get_current_win()
    keys("j<CR>") -- cell b, three lines
    api.nvim_win_set_cursor(0, { 2, 4 })
    local cell, float = api.nvim_get_current_buf(), nb.float.win
    -- As Neovim's own jump to a definition does it: the tag stack, the buffer, the cursor.
    local other = api.nvim_create_buf(true, false)
    api.nvim_buf_set_lines(other, 0, -1, false, { "def f():", "    return 1" })
    vim.cmd("normal! m'")
    vim.fn.settagstack(float, { items = { { tagname = "f", from = { cell, 2, 5, 0 } } } }, "t")
    api.nvim_win_set_buf(float, other)
    api.nvim_win_set_cursor(float, { 1, 4 })
    vim.wait(1000, function() return nb.float == nil and api.nvim_win_get_buf(parent) == other end, 5)
    t.eq({ other, { 1, 4 } }, { api.nvim_win_get_buf(parent), api.nvim_win_get_cursor(parent) })
    keys("<C-t>")
    vim.wait(1000, function() return nb.float ~= nil end, 5)
    t.eq({ nb.buf, "b", cell, { 2, 4 } }, { api.nvim_win_get_buf(parent), nb.float and nb.float.id, api.nvim_get_current_buf(), api.nvim_win_get_cursor(0) })
  end,

  ["a jump from one cell to another keeps the window, so Ctrl-T comes back"] = function()
    local nb = attach().ui
    keys("j<CR>") -- cell b
    api.nvim_win_set_cursor(0, { 3, 0 })
    local b, float = api.nvim_get_current_buf(), nb.float.win
    local made = vim.fn.bufadd(require("marimo.lib.uri").cell(nb.uri, "a"))
    vim.fn.bufload(made)
    vim.cmd("normal! m'")
    vim.fn.settagstack(float, { items = { { tagname = "x", from = { b, 3, 1, 0 } } } }, "t")
    api.nvim_win_set_buf(float, made)
    vim.wait(1000, function() return nb.float ~= nil and nb.float.id == "a" end, 5)
    t.eq({ "a", float }, { nb.float.id, nb.float.win })
    keys("<C-t>")
    vim.wait(1000, function() return nb.float ~= nil and nb.float.id == "b" end, 5)
    t.eq({ "b", b, { 3, 0 } }, { nb.float and nb.float.id, api.nvim_get_current_buf(), api.nvim_win_get_cursor(0) })
  end,

  ["a jump to a cell that has no buffer opens that cell"] = function()
    local nb = attach().ui
    keys("<CR>")
    -- Neovim makes a buffer for the name it was sent, with nothing in it.
    local name = require("marimo.lib.uri").cell(nb.uri, "b")
    local made = vim.fn.bufadd(name)
    vim.fn.bufload(made)
    t.eq({ "y = x + 1", "z = y * 2", "y" }, api.nvim_buf_get_lines(made, 0, -1, false), "it is given the cell's text, so the jump has a line to land on")
    t.eq({ made, "python", "acwrite" }, { nb.editors.b.buf, vim.bo[made].filetype, vim.bo[made].buftype }, "and is the cell's buffer from then on")
    api.nvim_win_set_buf(nb.float.win, made)
    api.nvim_win_set_cursor(nb.float.win, { 2, 4 })
    vim.wait(1000, function() return nb.float ~= nil and nb.float.id == "b" end, 5)
    t.eq({ "b", made, { 2, 4 } }, { nb.float.id, api.nvim_win_get_buf(nb.float.win), api.nvim_win_get_cursor(nb.float.win) })
  end,

  ["an edit a language server makes to a cell with no buffer, as a rename does, is a change to that cell"] = function()
    local program = attach()
    local nb = program.ui
    keys("<CR>") -- in cell a; cells b and c have no buffer
    local cell = require("marimo.lib.uri").cell
    local function replace(line, from, to, text) return { range = { start = { line = line, character = from }, ["end"] = { line = line, character = to } }, newText = text } end
    vim.lsp.util.apply_workspace_edit({
      changes = {
        [cell(nb.uri, "a")] = { replace(0, 0, 1, "first") },
        [cell(nb.uri, "b")] = { replace(0, 4, 5, "first") },
      },
    }, "utf-16")
    program:render()
    t.eq({ "first = 1", "y = first + 1\nz = y * 2\ny" }, { program.model.drafts.a.text, program.model.drafts.b and program.model.drafts.b.text })
    t.eq("y = first + 1", api.nvim_buf_get_lines(nb.buf, nb.frame.by_id.b.first - 1, nb.frame.by_id.b.first, false)[1], "and shows on the notebook")
    t.eq("a", nb.float.id, "the user stays where they were")
  end,

  ["a popup opened in a cell of one line is fitted to the screen, not to the cell"] = function()
    local nb = attach().ui
    keys("<CR>") -- cell a: one line
    t.eq(1, api.nvim_win_get_height(nb.float.win))
    local _, win = vim.lsp.util.open_floating_preview({ "one", "two", "three" }, "markdown", { border = "rounded" })
    t.eq(3, api.nvim_win_get_height(win))
    api.nvim_win_close(win, true)
  end,

  ["the notebook is opened on servers started for the kernel's Python, once that is found on this machine"] = function()
    local program = attach()
    local nb = program.ui
    local layer = require("marimo.lib.notebook_lsp")
    local real, opened, closed = layer.open, {}, 0
    layer.open = function(document, opts)
      opened[#opened + 1] = { document.uri, opts.server("ty"), opts.server("pyrefly"), opts.server("ruff") }
      return { update = function() end, attach = function() end, close = function() closed = closed + 1 end }
    end
    local ok, err = pcall(function()
      require("marimo.ui.lsp").close(nb)
      program:render()
      t.eq({ { address = nb.uri }, {}, {} }, { opened[1][2], opened[1][3], opened[1][4] }, "with no kernel: ty is given the notebook's own name, the others its file")
      local here = vim.fn.fnamemodify(vim.v.progpath, ":h") -- a directory that is on this machine
      program.model.ops["runtime.execute"] = true
      program:dispatch(Msg.received_events({ t.event("runtime", { id = "k1", notebook_id = "n1", created_at = "1", state = { status = "ready" } }) }))
      program:dispatch(Msg.received_events({ -- its answer, once it has been asked
        t.event("execution", { id = "e1", run_id = "r", runtime_id = "k1", state = { status = "running" } }),
        t.event("console", { id = "c1", execution_id = "e1", seq = 1, content = { kind = "text", stream = "stdout", text = "marimo.nvim:environment:" .. vim.json.encode({ prefix = here, executable = here .. "/python", host = vim.uv.os_gethostname() }) .. "\n" } }),
      }))
      vim.wait(2000, function()
        program:render()
        return #opened == 2
      end, 5)
      t.eq({ 2, 1 }, { #opened, closed }, "closed on the servers it was on, and opened again")
      t.eq({ settings = { ty = { configuration = { environment = { python = here } } } }, address = nb.uri }, opened[2][2])
      t.eq({ settings = { python = { pythonPath = here .. "/python" } } }, opened[2][3])
      t.eq({}, opened[2][4], "a server with nothing particular to it is used as it is")
    end)
    layer.open = real
    nb.served = nil
    if not ok then error(err, 0) end
  end,

  ["what a language server says of a cell shows on the notebook, where the cell's source is"] = function()
    local program = attach()
    local nb = program.ui
    local found = { { range = { start = { line = 1, character = 4 }, ["end"] = { line = 1, character = 5 } }, severity = 2, message = "y is suspect", code = "sus", source = "made-up" } }
    program:dispatch(Msg.diagnosed_cell("made-up", "b", found, "utf-16"))
    program:render()
    local ns = require("marimo.ui.diagnostics").server_ns("made-up")
    local first = nb.frame.by_id.b.first
    local function shown() return vim.tbl_map(function(d) return { d.lnum, d.col, d.end_col, d.severity, d.message, d.code } end, vim.diagnostic.get(nb.buf, { namespace = ns })) end
    t.eq({ { first, 4, 5, vim.diagnostic.severity.WARN, "y is suspect", "sus" } }, shown())
    t.eq("z = y * 2", api.nvim_buf_get_lines(nb.buf, first, first + 1, false)[1])
    -- In the cell's own buffer Neovim's client shows it, so it is not set there a second time.
    keys("j<CR>")
    t.eq({}, vim.diagnostic.get(nb.editors.b.buf))
    program:dispatch(Msg.diagnosed_cell("made-up", "b", {}, "utf-16"))
    program:render()
    t.eq({}, shown(), "and goes when the server takes it back")
  end,

  ["the editor opens over the notebook window the user is in"] = function()
    local nb = attach().ui
    keys("<CR>")
    vim.cmd("tab sbuffer " .. nb.buf) -- the editor stays behind, in the first tab
    t.eq(nb.buf, api.nvim_get_current_buf())
    keys("j")
    keys("<CR>")
    t.eq({ "b", api.nvim_get_current_win(), api.nvim_get_current_tabpage() }, { nb.float.id, nb.float.win, api.nvim_win_get_tabpage(nb.float.parent) })
    vim.cmd("noautocmd tabprevious") -- to the other window without the notebook noticing
    keys("<CR>")
    t.eq({ api.nvim_get_current_win(), api.nvim_get_current_tabpage() }, { nb.float.win, api.nvim_win_get_tabpage(nb.float.parent) })
    vim.cmd("tabonly")
  end,

  ["a cell split into a window of its own still leads back to the notebook, and keeps it attached"] = function()
    local program = attach()
    local nb = program.ui
    keys("j")
    keys("<CR>")
    vim.cmd("split")
    local split = api.nvim_get_current_win()
    keys("<Esc>")
    t.eq({ nb.buf, "b", nil, true }, { api.nvim_get_current_buf(), nb.selected, nb.float, api.nvim_win_is_valid(split) })
    api.nvim_set_current_win(split)
    vim.cmd("only") -- the notebook itself is on screen no longer
    vim.wait(50, function() return false end, 10)
    t.eq({ false, true }, { program.stopped == true, api.nvim_buf_is_valid(nb.buf) }, "a cell of it still is")
    keys("<Esc>")
    t.eq({ nb.buf, split, "b" }, { api.nvim_get_current_buf(), api.nvim_get_current_win(), nb.selected })
  end,

  ["a cell removed while the user types in it keeps its window until they stop"] = function()
    local program = attach()
    local nb = program.ui
    keys("<CR>")
    local win = nb.float.win
    vim.keymap.set("i", "<F5>", function()
      program:dispatch(Msg.received_events({ { name = "cell.removed", data = { id = "a" } }, t.event("document", t.document({ "b", "c" }, 2)) }))
      program:render()
      t.eq({ true, win }, { api.nvim_win_is_valid(win), api.nvim_get_current_win() }, "still typing in it")
    end, { buffer = true })
    keys("A  # one<F5> dd<Esc>")
    vim.wait(100, function() return false end, 10)
    program:render()
    t.eq({ false, nil }, { api.nvim_win_is_valid(win), nb.float and nb.float.id })
    t.eq({ "x = 1  # one dd", true }, { program.model.drafts.a.text, program.model.drafts.a.orphan }, "the keys went into the draft")
    t.eq({ "b", "c" }, program.model.doc.order, "and deleted nothing")
  end,

  ["a host change to an open cell is written into its buffer"] = function()
    local program = attach()
    keys("j")
    keys("<CR>")
    program:dispatch(Msg.received_events({ t.event("cell", t.cell("b", "y = x + 100\nz = y * 2\ny", 2)), t.event("document", t.document({ "a", "b", "c" }, 2)) }))
    t.eq("y = x + 100", api.nvim_buf_get_lines(0, 0, 1, false)[1])
  end,

  [":write! does not replace a file a notebook holds, but can write a copy"] = function()
    local lock = require("marimo.ui.source_lock")
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local file, copy = dir .. "/nb.py", dir .. "/copy.py"
    vim.fn.writefile({ "x = 1" }, file)
    vim.cmd("silent! %bwipeout!")
    vim.cmd.edit(file)
    local release = lock.hold(file)
    local ok, err = pcall(function()
      vim.bo.modifiable = true
      api.nvim_buf_set_lines(0, 0, -1, false, { "x = 2" })
      t.eq(false, (pcall(vim.cmd, "silent write!")))
      t.eq({ { "x = 1" }, true }, { vim.fn.readfile(file), vim.bo.modified })
      vim.cmd("silent write! " .. vim.fn.fnameescape(copy))
      t.eq({ "x = 2" }, vim.fn.readfile(copy))
    end)
    release()
    vim.cmd("silent! %bwipeout!")
    vim.fn.delete(dir, "rf")
    assert(ok, err)
  end,
}
