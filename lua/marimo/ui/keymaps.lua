-- Commands and keys for the notebook buffer and the cell buffers.
--
-- A handler reads what it needs from the editor (the cell under the cursor,
-- a count, a confirmation) and sends a message. It decides nothing else.

local api = vim.api
local Msg = require("marimo.app.msg")

local M = {}

-- Use the installed buffer-local maps so help also follows FileType overrides.
local function help(buf)
  local lines = { ":w saves the notebook. :w! keeps your draft in a conflict.", "" }
  for _, mode in ipairs({ { "n", "Normal" }, { "i", "Insert" }, { "x", "Visual" } }) do
    local rows = {}
    for _, mapping in ipairs(api.nvim_buf_get_keymap(buf, mode[1])) do
      local desc = mapping.desc and mapping.desc:match("^marimo: (.+)")
      if desc then rows[#rows + 1] = ("  %-16s %s"):format(mapping.lhs, desc) end
    end
    if #rows > 0 then
      table.sort(rows)
      lines[#lines + 1] = mode[2]
      vim.list_extend(lines, rows)
      lines[#lines + 1] = ""
    end
  end
  lines[#lines + 1] = "Commands"
  for name, cmd in vim.spairs(api.nvim_buf_get_commands(buf, {})) do
    if vim.startswith(name, "Marimo") then
      -- 0.12 puts a Lua command's description in definition; 0.13 has desc.
      lines[#lines + 1] = ("  :%-20s %s"):format(name, cmd.desc or cmd.definition)
    end
  end
  require("marimo.effects").show("marimo help", table.concat(lines, "\n"), false)
end

--- The cells last yanked, for as long as the register still holds their text.
---@type { text: string, cells: string[] }?
M.yanked = nil

local function fresh_id() return "c" .. vim.fn.sha256(vim.fn.tempname() .. tostring(vim.uv.hrtime())):sub(1, 12) end

local leader_keys = { Run = "r", Output = "o", Variables = "v", Save = "s" }
local run_keys = { Run = "<C-CR>", RunNext = "<S-CR>" }

--- Commands and keys that work in both the notebook and a cell.
---@param nb marimo.ui.Notebook
---@param buf integer
---@param current fun(): string? The cell the command applies to.
local function common(nb, buf, current)
  local program = nb.program
  local function command(name, desc, callback, opts)
    local cmd = "Marimo" .. name
    api.nvim_buf_create_user_command(buf, cmd, callback, vim.tbl_extend("force", { desc = desc }, opts or {}))
    local rhs, map_opts = "<Cmd>" .. cmd .. "<CR>", { buffer = buf, desc = "marimo: " .. desc }
    if leader_keys[name] then vim.keymap.set("n", "<localleader>" .. leader_keys[name], rhs, map_opts) end
    if run_keys[name] then vim.keymap.set({ "n", "i" }, run_keys[name], rhs, map_opts) end
  end
  --- Run `action` with the current cell, or say there is none.
  local function on_cell(action)
    return function(args)
      local id = current()
      if not id then return require("marimo.effects").notify("Select a cell") end
      action(id, args)
    end
  end
  command("Help", "Show keys and commands for this buffer", function() help(buf) end)
  command("Run", "Run this cell", on_cell(function(id) program:dispatch(Msg.invoked_run_cell(id, false)) end))
  command("RunNext", "Run and advance to the next cell", on_cell(function(id) program:dispatch(Msg.invoked_run_cell(id, true)) end))
  command("RunStale", "Run cells that need running", function() program:dispatch(Msg.invoked_run_stale()) end)
  command("RunAll", "Run all enabled cells", function() program:dispatch(Msg.invoked_run_all()) end)
  command("Stale", "List cells that need running", function() program:dispatch(Msg.invoked_stale_list()) end)
  command("Interrupt", "Interrupt execution", function() program:dispatch(Msg.invoked_interrupt()) end)
  command("Save", "Save the notebook", function() nb:save() end)
  command("Output", "Show cell output", on_cell(function(id) program:dispatch(Msg.invoked_output(id)) end))
  command("Variables", "Show variables", function() program:dispatch(Msg.invoked_variables()) end)
  command("Diff", "Show differences between the draft and host", on_cell(function(id) program:dispatch(Msg.invoked_diff(id)) end))
  command("Reload", "Reload the cell from the host (! discards a conflicting draft)", on_cell(function(id, args) program:dispatch(Msg.invoked_reload(id, args.bang)) end), { bang = true })
  command("Open", "Open the notebook in the host interface", function() program:dispatch(Msg.invoked_open()) end)
  command("Close", "Detach from the notebook", function() program:dispatch(Msg.invoked_close()) end)
  command("Input", "Answer a prompt from this cell", on_cell(function(id)
    local input = nb.frame and nb.frame.cells[id] and nb.frame.cells[id].input
    if not input then return require("marimo.effects").notify("No prompt is waiting in this cell") end
    local prompt = (input.prompt ~= "" and input.prompt or "input") .. " "
    if input.password then
      program:dispatch(Msg.answered_input(input.id, vim.fn.inputsecret(prompt)))
    else
      vim.ui.input({ prompt = prompt }, function(value)
        if value then program:dispatch(Msg.answered_input(input.id, value)) end
      end)
    end
  end))

  vim.keymap.set({ "n", "i" }, "<LeftMouse>", function()
    return nb:run_hit(vim.fn.getmousepos()) and "<Cmd>MarimoRun<CR>" or "<LeftMouse>"
  end, { buffer = buf, expr = true })
end

--- Keys for the notebook buffer, where the cursor selects a cell.
---@param nb marimo.ui.Notebook
function M.notebook(nb)
  local buf, program = nb.buf, nb.program
  local editor = require("marimo.ui.editor")
  local function current()
    local span = nb:at(api.nvim_win_get_cursor(0)[1])
    return span and span.id
  end
  common(nb, buf, current)
  local function map(key, action, desc) vim.keymap.set("n", key, action, { buffer = buf, desc = "marimo: " .. desc }) end

  api.nvim_buf_create_user_command(buf, "MarimoEdit", function() editor.open(nb, current()) end, { desc = "Edit the selected cell" })
  map("<CR>", "<Cmd>MarimoEdit<CR>", "Edit the cell")
  map("i", function() editor.open(nb, current(), true) end, "Edit the cell in Insert mode")

  local function below_last_output() vim.cmd("normal! Gzb") end
  for key, delta in pairs({ j = 1, k = -1, ["]c"] = 1, ["[c"] = -1 }) do
    map(key, function()
      local spans = nb.frame and nb.frame.spans or {}
      local at_end = vim.fn.line(".") == vim.fn.line("$")
      if #spans == 0 or (at_end and delta > 0) then return end
      local index = #spans + 1
      if not at_end then
        local id = current()
        for i, span in ipairs(spans) do
          if span.id == id then index = i end
        end
      end
      local target = index + delta * vim.v.count1
      if key == "j" and target > #spans then return below_last_output() end
      nb:select(spans[math.max(1, math.min(target, #spans))].id, api.nvim_get_current_win())
    end, "Select a cell")
  end
  map("gg", function()
    local spans = nb.frame and nb.frame.spans or {}
    if #spans > 0 then nb:select(spans[math.min(vim.v.count1, #spans)].id, api.nvim_get_current_win()) end
  end, "Select the first or the counted cell")
  map("G", function()
    local spans = nb.frame and nb.frame.spans or {}
    if #spans == 0 then return end
    if vim.v.count == 0 then return below_last_output() end
    nb:select(spans[math.min(vim.v.count, #spans)].id, api.nvim_get_current_win())
  end, "Go below the last output, or select the counted cell")

  -- Cells answer to the keys Vim gives lines: a cell acts as a closed fold.
  local function send(msg)
    program:dispatch(msg)
    nb:landed()
  end

  --- The ids of `count` cells from the current one down.
  local function counted(count)
    local spans, ids = nb.frame and nb.frame.spans or {}, {}
    local from = current()
    for index, span in ipairs(spans) do
      if span.id == from then
        for i = index, math.min(#spans, index + count - 1) do
          ids[#ids + 1] = spans[i].id
        end
      end
    end
    return ids
  end

  --- The ids of the cells a Visual selection touches. Ends Visual mode.
  local function selected()
    local first, last = vim.fn.line("v"), vim.fn.line(".")
    if first > last then first, last = last, first end
    vim.cmd("normal! \27")
    local ids = {}
    for _, span in ipairs(nb.frame and nb.frame.spans or {}) do
      if span.header <= last and span.bottom >= first then ids[#ids + 1] = span.id end
    end
    return ids
  end

  --- Put cells in the register as text, and remember where one ends and the
  --- next begins for as long as the register holds that text.
  local function yank(ids)
    local cells = {}
    for _, id in ipairs(ids) do
      cells[#cells + 1] = table.concat(nb.frame.by_id[id].lines, "\n")
    end
    if #cells == 0 then return end
    vim.fn.setreg(vim.v.register, table.concat(cells, "\n") .. "\n", "l")
    M.yanked = { text = vim.fn.getreg(vim.v.register), cells = cells }
  end

  --- Add cells holding what the register holds: the cells it was yanked
  --- from, or one cell for any other text.
  local function paste(above)
    local text = vim.fn.getreg(vim.v.register)
    if text == "" then return end
    local sources = M.yanked and M.yanked.text == text and M.yanked.cells or { (text:gsub("\n$", "")) }
    local cells = {}
    for _ = 1, vim.v.count1 do
      for _, code in ipairs(sources) do
        cells[#cells + 1] = { id = fresh_id(), code = code }
      end
    end
    send(Msg.invoked_insert(current() or "", above, cells))
  end

  --- Add an empty cell and start typing in it.
  local function open_new(above)
    local id = fresh_id()
    send(Msg.invoked_insert(current() or "", above, { { id = id, code = "" } }))
    if nb.frame and nb.frame.by_id[id] then editor.open(nb, id, true) end
  end

  local function delete(ids)
    yank(ids)
    if #ids > 0 then send(Msg.invoked_delete_cells(ids)) end
  end

  map("o", function() open_new(false) end, "Add a cell below and edit it")
  map("O", function() open_new(true) end, "Add a cell above and edit it")
  map("dd", function() delete(counted(vim.v.count1)) end, "Delete the cell")
  map("yy", function() yank(counted(vim.v.count1)) end, "Yank the cell")
  map("p", function() paste(false) end, "Paste cells below")
  map("P", function() paste(true) end, "Paste cells above")
  map("]e", function() send(Msg.invoked_move_cell(current() or "", vim.v.count1)) end, "Move the cell down")
  map("[e", function() send(Msg.invoked_move_cell(current() or "", -vim.v.count1)) end, "Move the cell up")
  map("u", function() send(Msg.invoked_undo()) end, "Undo the last change to the cells")
  map("<C-r>", function() send(Msg.invoked_redo()) end, "Redo it")
  vim.keymap.set("x", "y", function() yank(selected()) end, { buffer = buf, desc = "marimo: Yank the selected cells" })
  vim.keymap.set("x", "d", function() delete(selected()) end, { buffer = buf, desc = "marimo: Delete the selected cells" })

  local commands = {
    Add = { "a", "Add a cell below", function() send(Msg.invoked_insert(current() or "", false, { { id = fresh_id(), code = "" } })) end },
    Duplicate = { "d", "Duplicate the cell", function() send(Msg.invoked_duplicate_cell(current() or "", fresh_id())) end },
    Up = { "k", "Move the cell up", function() send(Msg.invoked_move_cell(current() or "", -1)) end },
    Down = { "j", "Move the cell down", function() send(Msg.invoked_move_cell(current() or "", 1)) end },
    Delete = { "x", "Delete the cell", function() delete(counted(1)) end },
  }
  for name, entry in pairs(commands) do
    api.nvim_buf_create_user_command(buf, "Marimo" .. name, entry[3], { desc = entry[2] })
    map("<localleader>" .. entry[1], "<Cmd>Marimo" .. name .. "<CR>", entry[2])
  end
end

--- Keys for a cell buffer, shown in the editor window.
---@param nb marimo.ui.Notebook
---@param id string
---@param buf integer
function M.cell(nb, id, buf)
  local editor = require("marimo.ui.editor")
  common(nb, buf, function() return id end)
  local function map(mode, key, action, opts)
    vim.keymap.set(mode, key, action, vim.tbl_extend("force", opts, { buffer = buf, desc = "marimo: " .. opts.desc }))
  end
  map("n", "j", function() editor.move_lines(nb, 1) end, { desc = "Down a notebook line" })
  map("n", "k", function() editor.move_lines(nb, -1) end, { desc = "Up a notebook line" })
  for _, key in ipairs({ "[[", "]]", "[]", "][" }) do
    map("n", key, function() editor.section_motion(nb, id, key) end, { desc = "Jump to a cell boundary" })
  end
  map("n", "]c", function() editor.jump(nb, id, vim.v.count1) end, { desc = "Next cell" })
  map("n", "[c", function() editor.jump(nb, id, -vim.v.count1) end, { desc = "Previous cell" })

  api.nvim_buf_create_user_command(buf, "MarimoNotebook", function() editor.leave(nb, id) end, { desc = "Back to the notebook" })
  map("n", "<Esc>", "<Cmd>MarimoNotebook<CR>", { desc = "Back to the notebook" })
  map("i", "<C-c>", "<Esc><Cmd>MarimoNotebook<CR>", { desc = "Back to the notebook" })

  for _, wheel in ipairs({ "<ScrollWheelUp>", "<ScrollWheelDown>" }) do
    map({ "n", "i" }, wheel, function()
      local float, mouse = nb.float, vim.fn.getmousepos()
      if not float or (mouse.winid ~= float.win and mouse.winid ~= float.parent) then return wheel end
      if mouse.winid == float.win then
        local more = wheel == "<ScrollWheelUp>" and vim.fn.line("w0") > 1
          or wheel == "<ScrollWheelDown>" and vim.fn.line("w$") < vim.fn.line("$")
        if more then return wheel end
      end
      -- At the cell's edge, hand the same wheel event to the notebook.
      local leave_insert = vim.fn.mode():sub(1, 1) == "i" and "<Esc>" or ""
      return leave_insert .. "<Cmd>MarimoNotebook<CR>" .. wheel
    end, { expr = true, desc = "Scroll the cell, then the notebook" })
  end
end

return M
