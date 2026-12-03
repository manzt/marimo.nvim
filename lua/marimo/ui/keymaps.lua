-- Commands and keys for the notebook buffer and the cell buffers.
--
-- A handler reads what it needs from the editor (the cell under the cursor,
-- a count, a confirmation) and sends a message. It decides nothing else.

local api = vim.api
local Msg = require("marimo.app.msg")

local M = {}

M.help = table.concat({
  "Notebook: j/k select   Enter edit   i insert   gg first cell   G below last output",
  "Cells: o/O add   dd delete   yy yank   p/P paste   [e ]e move   u undo   Ctrl-R redo",
  "       counts work (3dd), and so do y and d on a Visual selection",
  "Cell: Esc (Normal) or Ctrl-C (Insert) returns   [[ ]] cell starts   [] ][ cell ends   [c ]c other cells",
  "Ctrl-Enter run   Shift-Enter run and advance   :w save",
  ":MarimoStale list cells to run   :MarimoRunStale run them   :MarimoRunAll run all   :MarimoInterrupt stop",
  "<localleader>r run   o output   v variables   s save",
  "<localleader>d duplicate a cell",
  ":MarimoDiff inspect a conflicting draft   :w! keep it   :MarimoReload! discard it",
  ":MarimoOpen host interface",
  ":MarimoInput answer a prompt from running code   :MarimoClose detach",
}, "\n")

--- The cells last yanked, for as long as the register still holds their text.
---@type { text: string, cells: string[] }?
M.yanked = nil

local function fresh_id() return "c" .. vim.fn.sha256(vim.fn.tempname() .. tostring(vim.uv.hrtime())):sub(1, 12) end

--- Commands and keys that work in both the notebook and a cell.
---@param nb marimo.ui.Notebook
---@param buf integer
---@param current fun(): string? The cell the command applies to.
local function common(nb, buf, current)
  local program = nb.program
  local function command(name, callback, opts) api.nvim_buf_create_user_command(buf, "Marimo" .. name, callback, opts or {}) end
  --- Run `action` with the current cell, or say there is none.
  local function on_cell(action)
    return function(args)
      local id = current()
      if not id then return require("marimo.effects").notify("Select a cell") end
      action(id, args)
    end
  end
  command("Run", on_cell(function(id) program:dispatch(Msg.invoked_run_cell(id, false)) end))
  command("RunNext", on_cell(function(id) program:dispatch(Msg.invoked_run_cell(id, true)) end))
  command("RunStale", function() program:dispatch(Msg.invoked_run_stale()) end)
  command("RunAll", function() program:dispatch(Msg.invoked_run_all()) end)
  command("Stale", function() program:dispatch(Msg.invoked_stale_list()) end)
  command("Interrupt", function() program:dispatch(Msg.invoked_interrupt()) end)
  command("Save", function() nb:save() end)
  command("Output", on_cell(function(id) program:dispatch(Msg.invoked_output(id)) end))
  command("Variables", function() program:dispatch(Msg.invoked_variables()) end)
  command("Diff", on_cell(function(id) program:dispatch(Msg.invoked_diff(id)) end))
  command("Reload", on_cell(function(id, args) program:dispatch(Msg.invoked_reload(id, args.bang)) end), { bang = true })
  command("Open", function() program:dispatch(Msg.invoked_open()) end)
  command("Close", function() program:dispatch(Msg.invoked_close()) end)
  command("Input", on_cell(function(id)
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

  for key, name in pairs({ ["<C-CR>"] = "MarimoRun", ["<S-CR>"] = "MarimoRunNext" }) do
    vim.keymap.set({ "n", "i" }, key, "<Cmd>" .. name .. "<CR>", { buffer = buf, desc = name })
  end
  for key, name in pairs({ r = "Run", o = "Output", v = "Variables", s = "Save" }) do
    vim.keymap.set("n", "<localleader>" .. key, "<Cmd>Marimo" .. name .. "<CR>", { buffer = buf, desc = "marimo: " .. name })
  end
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
  local function map(key, action, desc) vim.keymap.set("n", key, action, { buffer = buf, desc = desc }) end

  api.nvim_buf_create_user_command(buf, "MarimoEdit", function() editor.open(nb, current()) end, {})
  api.nvim_buf_create_user_command(buf, "MarimoHelp", function() require("marimo.effects").show("Notebook", M.help, false) end, {})
  map("<CR>", function() editor.open(nb, current()) end, "Edit the cell")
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
  vim.keymap.set("x", "y", function() yank(selected()) end, { buffer = buf, desc = "Yank the selected cells" })
  vim.keymap.set("x", "d", function() delete(selected()) end, { buffer = buf, desc = "Delete the selected cells" })

  local commands = {
    Add = { "a", function() send(Msg.invoked_insert(current() or "", false, { { id = fresh_id(), code = "" } })) end },
    Duplicate = { "d", function() send(Msg.invoked_duplicate_cell(current() or "", fresh_id())) end },
    Up = { "k", function() send(Msg.invoked_move_cell(current() or "", -1)) end },
    Down = { "j", function() send(Msg.invoked_move_cell(current() or "", 1)) end },
    Delete = { "x", function() delete(counted(1)) end },
  }
  for name, entry in pairs(commands) do
    api.nvim_buf_create_user_command(buf, "Marimo" .. name, entry[2], {})
    map("<localleader>" .. entry[1], "<Cmd>Marimo" .. name .. "<CR>", name .. " cell")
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
    vim.keymap.set(mode, key, action, vim.tbl_extend("force", { buffer = buf }, opts or {}))
  end
  map("n", "j", function() editor.move_lines(nb, 1) end, { desc = "Down a notebook line" })
  map("n", "k", function() editor.move_lines(nb, -1) end, { desc = "Up a notebook line" })
  for _, key in ipairs({ "[[", "]]", "[]", "][" }) do
    map("n", key, function() editor.section_motion(nb, id, key) end, { desc = "Jump to a cell boundary" })
  end
  map("n", "]c", function() editor.jump(nb, id, vim.v.count1) end, { desc = "Next cell" })
  map("n", "[c", function() editor.jump(nb, id, -vim.v.count1) end, { desc = "Previous cell" })

  api.nvim_buf_create_user_command(buf, "MarimoNotebook", function() editor.leave(nb, id) end, {})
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
