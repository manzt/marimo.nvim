-- Commands and keys for the notebook, its cell editors, and the minimap.
--
-- A handler reads what it needs from the editor (the cell under the cursor,
-- a count, a confirmation) and sends a message. It decides nothing else.

local api = vim.api
local Msg = require("marimo.app.msg")
local edits = require("marimo.ui.cell_edits")
local uri = require("marimo.lib.uri")

local M = {}

-- Read the installed buffer-local mappings so help follows FileType overrides.
---@param buf integer
---@param intro? string Usage notes shown above the installed mappings.
local function help(buf, intro)
  local palette = require("marimo.ui.palette")
  palette.show("marimo help", function(add_line)
    for _, line in ipairs(vim.split(intro or ":w saves the notebook. :w! keeps your draft in a conflict.", "\n")) do
      add_line(2, { { line } })
    end
    for _, mode in ipairs({ { "n", "Normal" }, { "i", "Insert" }, { "x", "Visual" } }) do
      local rows = {}
      for _, mapping in ipairs(api.nvim_buf_get_keymap(buf, mode[1])) do
        local desc = mapping.desc and mapping.desc:match("^marimo: (.+)")
        if desc then rows[#rows + 1] = { key = mapping.lhs, desc = desc } end
      end
      if #rows > 0 then
        table.sort(rows, function(a, b) return a.key < b.key end)
        add_line(0, {})
        palette.shortcuts(add_line, rows, mode[2])
      end
    end
    local commands = {}
    for name, cmd in vim.spairs(api.nvim_buf_get_commands(buf, {})) do
      if vim.startswith(name, "Marimo") then
        commands[#commands + 1] = { key = ":" .. name, desc = cmd.desc or cmd.definition }
      end
    end
    add_line(0, {})
    palette.shortcuts(add_line, commands, "Commands")
  end)
end

local local_leader_keys = { Variables = "v", Diagnostics = "e", Env = "pm" }

local function bind_rename(nb, buf, current)
  local desc = "Rename the cell"
  api.nvim_buf_create_user_command(buf, "MarimoRename", function(args)
    local id = current()
    local cell = id and nb.frame and nb.frame.cells[id]
    if not cell or not cell.editable then return require("marimo.effects").notify("Select an editable cell") end
    local function submit(value)
      if value == nil then return end
      local name = vim.trim(value)
      if name == "" then name = "_" end
      if name ~= cell.name then nb:edit_cells(Msg.invoked_rename_cell(id, cell.name, name)) end
    end
    if args.args ~= "" then return submit(args.args) end
    vim.ui.input({ prompt = "Cell name: ", default = cell.name }, submit)
  end, { desc = desc, nargs = "?" })
end

-- Notebook views can use the same rename keys as their source. LspAttach
-- mappings may only become available when the first Python cell is opened.
local function inherit_rename(nb, buf, group)
  local seen = {}
  local function is_rename(map)
    -- Neovim's built-in grn wraps the function so LSP can load lazily.
    return map.callback == vim.lsp.buf.rename or (map.lhs == "grn" and map.desc == "vim.lsp.buf.rename()")
  end
  local function bind(lhs)
    if seen[lhs] then return end
    seen[lhs] = true
    api.nvim_buf_call(buf, function()
      local map = vim.fn.maparg(lhs, "n", false, true)
      if vim.tbl_isempty(map) or (map.buffer == 0 and is_rename(map)) then
        vim.keymap.set("n", lhs, "<Cmd>MarimoRename<CR>", { buffer = buf, desc = "marimo: Rename the cell" })
      end
    end)
  end
  local function copy(mappings)
    for _, map in ipairs(mappings) do
      if is_rename(map) then bind(map.lhs) end
    end
  end
  -- A notebook opened from the picker may have no Python buffer or LSP mappings yet.
  bind(vim.fn.keytrans(vim.keycode("<leader>rn")))
  local file = nb.program.model.book.file
  local source = file and uri.buffer(file)
  if source then copy(api.nvim_buf_get_keymap(source, "n")) end
  for _, cell in pairs(nb.editors) do
    if api.nvim_buf_is_loaded(cell.buf) then copy(api.nvim_buf_get_keymap(cell.buf, "n")) end
  end
  copy(api.nvim_get_keymap("n"))
  api.nvim_create_autocmd("LspAttach", { group = group, callback = function(event)
    local name = api.nvim_buf_get_name(event.buf)
    if name ~= file and not uri.cell_id(nb.uri, name) then return end
    vim.schedule(function()
      if api.nvim_buf_is_valid(buf) and api.nvim_buf_is_loaded(event.buf) then copy(api.nvim_buf_get_keymap(event.buf, "n")) end
    end)
  end })
end

local function bind_minimap_toggle(nb, buf)
  api.nvim_buf_create_user_command(buf, "MarimoMinimap", function()
    require("marimo.ui.minimap").toggle(nb)
  end, { desc = "Toggle the notebook dependency minimap" })
  vim.keymap.set("n", "<leader>mm", "<Cmd>MarimoMinimap<CR>", { buffer = buf, desc = "marimo: Toggle the minimap" })
end

--- :MarimoRun and :MarimoRunNext, and their keys. A range runs the cells on
--- those lines, as Visual mode gives it. Otherwise the current cell runs, with
--- the cells after it that a count adds.
---@param nb marimo.ui.Notebook
---@param buf integer
---@param current fun(): string? The cell under the cursor in this view.
---@param cells fun(first: integer, last: integer): string[] The cells on these lines of `buf`.
---@param modes string[] Modes for the keys, besides Visual.
local function bind_run(nb, buf, current, cells, modes)
  api.nvim_buf_create_user_command(buf, "MarimoCancel", function()
    local id = current()
    local cell = id and nb.frame and nb.frame.cells[id]
    nb.program:dispatch(Msg.invoked_cancel(cell and cell.pending_run_id))
  end, { desc = "Cancel the run for the selected cell" })
  for name, advance in pairs({ Run = false, RunNext = true }) do
    local cmd, desc = "Marimo" .. name, advance and "Run cells and advance" or "Run cells"
    api.nvim_buf_create_user_command(buf, cmd, function(args)
      local ids = {}
      if args.range > 0 then
        ids = cells(args.line1, args.line2)
      else
        local order = nb.frame and nb.frame.order or {}
        local index = vim.fn.index(order, current() or "") + 1
        if index > 0 then ids = vim.list_slice(order, index, index + vim.v.count1 - 1) end
      end
      -- Advancing moves on from the last cell that ran, so start there.
      local win = nb:window()
      if advance and win and ids[1] and nb:current() ~= ids[#ids] then nb:select(ids[#ids], win) end
      nb.program:dispatch(Msg.invoked_run_cells(ids, advance))
    end, { range = true, desc = desc })
    local key, opts = advance and "<S-CR>" or "<C-CR>", { buffer = buf, desc = "marimo: " .. desc }
    vim.keymap.set(modes, key, "<Cmd>" .. cmd .. "<CR>", opts)
    vim.keymap.set("x", key, "<Esc><Cmd>'<,'>" .. cmd .. "<CR>", opts)
  end
end

-- The same cell operations apply to a minimap row and a notebook frame.
-- A sidebar mapping previews its row and passes the notebook window to the action.
---@param nb marimo.ui.Notebook
---@param buf integer
---@param map fun(key: string, action: fun(win?: integer), desc: string, mode?: string|string[])
---@param current fun(): string? The cell under the cursor in this view.
local function bind_cell_edits(nb, buf, map, current)
  local sidebar = buf ~= nb.buf
  local editor = require("marimo.ui.editor")
  local function cells(first, last)
    if sidebar then return nb.frame and vim.list_slice(nb.frame.order, first, last) or {} end
    local ids = {}
    for _, span in ipairs(nb.frame and nb.frame.spans or {}) do
      if span.header <= last and span.bottom >= first then ids[#ids + 1] = span.id end
    end
    return ids
  end
  local function selected()
    vim.cmd("normal! \27")
    return cells(vim.fn.line("'<"), vim.fn.line("'>"))
  end

  local function open_new(above)
    local id = edits.add(nb, current(), above)
    if id then editor.open(nb, id, true) end
  end
  map("i", function() editor.open(nb, current(), true) end, "Edit the cell in Insert mode")
  map(sidebar and "o" or "b", function() open_new(false) end, "Add a cell below and edit it")
  map(sidebar and "O" or "a", function() open_new(true) end, "Add a cell above and edit it")
  map("]<Space>", function() edits.add(nb, current(), false, vim.v.count1, true) end, "Add blank cells below")
  map("[<Space>", function() edits.add(nb, current(), true, vim.v.count1, true) end, "Add blank cells above")
  map("p", function() edits.put(nb, current(), false, vim.v.register, vim.v.count1) end, "Paste cells below")
  map("P", function() edits.put(nb, current(), true, vim.v.register, vim.v.count1) end, "Paste cells above")
  map("u", function() nb:edit_cells(Msg.invoked_undo()) end, "Undo the last change to the cells")
  map("<C-r>", function() nb:edit_cells(Msg.invoked_redo()) end, "Redo the last change to the cells")
  for key, verb in pairs({ y = "Yank", d = "Delete" }) do
    map(key .. key, function(win)
      local _, first = nb:at(api.nvim_win_get_cursor(win or 0)[1])
      if first then
        local ids = vim.list_slice(nb.frame.order, first, first + vim.v.count1 - 1)
        edits.apply_operator(nb, key, ids, vim.v.register)
      end
    end, verb .. " the cell")
    map(key, function()
      local register = vim.v.register
      if sidebar and vim.fn.mode() ~= "V" then
        return vim.cmd.normal({ args = { '"' .. register .. key }, bang = true })
      end
      edits.apply_operator(nb, key, selected(), register)
    end, verb .. " the selected cells", "x")
  end
  for key, delta in pairs({ ["]e"] = 1, ["[e"] = -1 }) do
    map(key, function()
      local active, distance = current(), delta * vim.v.count1
      local ids = vim.fn.mode() == "n" and { active } or selected()
      if not active or #ids == 0 then return end
      nb:edit_cells(Msg.invoked_move_cells(ids, distance))
      nb:focus(active)
    end, delta > 0 and "Move cells down" or "Move cells up", { "n", "x" })
  end

  bind_run(nb, buf, current, cells, { "n" })
  api.nvim_buf_create_user_command(buf, "MarimoAdd", function() edits.add(nb, current(), false) end, { desc = "Add a cell below" })
  api.nvim_buf_create_user_command(buf, "MarimoDuplicate", function() edits.duplicate(nb, current()) end, { desc = "Duplicate the cell" })
end

--- Install commands and mappings in the sidebar's scratch buffer.
---@param nb marimo.ui.Notebook
---@param buf integer Minimap buffer ID.
---@param group integer Autocommands removed when the sidebar closes.
---@param preview fun(): integer? Reveal the sidebar row and return its notebook window.
---@param toggle_dependencies fun() Switch between the overview and the current cell's dependencies.
function M.minimap(nb, buf, group, preview, toggle_dependencies)
  bind_minimap_toggle(nb, buf)
  api.nvim_buf_create_user_command(buf, "MarimoHelp", function()
    help(buf, table.concat({
      "Each row is a cell in notebook order. Use j/k to preview a cell or / to search.",
      "Use V to select whole cells, or i to edit the source of the cell under the cursor.",
      "● marks a cell that defines a name or has a connection. Other cells use ·.",
      "",
      "In the dependency view, the current cell has a highlighted background.",
      "Inputs shift left and consumers shift right. Branches join direct neighbors.",
      "The short strokes in ╶● and ●╴ show an input or consumer on that side.",
      "The overview centers every node. Moving in the sidebar keeps the chosen view.",
      "Returning to the notebook or a cell editor shows that cell's dependencies.",
    }, "\n"))
  end, { desc = "Show minimap keys and graph symbols" })
  local function map(key, action, desc, mode)
    vim.keymap.set(mode or "n", key, function()
      -- A search or counted motion can reach this mapping before CursorMoved.
      local win = preview()
      if win then action(win) end
    end, { buffer = buf, desc = "marimo: " .. desc })
  end
  local function current() return nb.frame and nb.frame.order[vim.fn.line(".")] end
  bind_cell_edits(nb, buf, map, current)
  bind_rename(nb, buf, current)
  map("f", api.nvim_set_current_win, "Return to the previewed cell")
  map("<CR>", toggle_dependencies, "Toggle the overview and dependency view")
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, "<Cmd>MarimoMinimap<CR>", { buffer = buf, desc = "marimo: Close the minimap" })
  end
  inherit_rename(nb, buf, group)
end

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
    if local_leader_keys[name] then vim.keymap.set("n", "<localleader>" .. local_leader_keys[name], rhs, map_opts) end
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
  command("Env", "Edit the running sandbox environment", function() require("marimo.env").open(nb) end)
  bind_minimap_toggle(nb, buf)
  bind_rename(nb, buf, current)
  command("RunStale", "Run cells that need running", function() program:dispatch(Msg.invoked_run_stale()) end)
  command("RunAll", "Run all enabled cells", function() program:dispatch(Msg.invoked_run_all()) end)
  command("Stale", "List cells that need running", function() program:dispatch(Msg.invoked_stale_list()) end)
  command("Start", "Start the notebook's kernel", function() program:dispatch(Msg.invoked_runtime("runtime.start")) end)
  command("Restart", "Restart the notebook with a fresh kernel", function() program:dispatch(Msg.invoked_runtime("runtime.restart")) end)
  command("Stop", "Stop the kernel and keep the notebook open", function() program:dispatch(Msg.invoked_runtime("runtime.stop")) end)
  command("Interrupt", "Interrupt execution", function() program:dispatch(Msg.invoked_interrupt()) end)
  command("Diagnostics", "Show all diagnostics on this line", function() require("marimo.ui.diagnostics").open_line(nb) end)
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
---@param group integer Autocommands removed when the notebook closes.
function M.notebook(nb, group)
  local buf = nb.buf
  local editor = require("marimo.ui.editor")
  local function current()
    local span = nb:at(api.nvim_win_get_cursor(0)[1])
    return span and span.id
  end
  common(nb, buf, current)
  -- Cell operations use whole cells. Inside output these keys operate on text.
  local text_keys = { j = true, k = true, V = true, yy = true, dd = true, y = true, d = true }
  local function map(key, action, desc, mode)
    if text_keys[key] then
      local cell_action = action
      action = function()
        local row = vim.fn.line(mode == "x" and "v" or ".")
        local span = nb:at(row)
        if span and row > span.bottom and row < span.last then
          local count = vim.v.count > 0 and tostring(vim.v.count) or ""
          return vim.cmd.normal({ args = { '"' .. vim.v.register .. count .. key }, bang = true })
        end
        return cell_action()
      end
    end
    vim.keymap.set(mode or "n", key, action, { buffer = buf, desc = "marimo: " .. desc })
  end

  api.nvim_buf_create_user_command(buf, "MarimoEdit", function() editor.open(nb, current()) end, { desc = "Edit the selected cell" })
  map("<CR>", "<Cmd>MarimoEdit<CR>", "Edit the cell")

  local function target_index(offset)
    local row = vim.fn.line(".")
    local _, index = nb:at(row)
    if row == vim.fn.line("$") then
      if offset >= 0 then return end
      offset = offset + 1 -- one step up from below the final output reaches the last cell
    end
    return index and index + offset
  end

  local function open_line(below)
    local target = target_index(below and vim.v.count1 - 1 or -vim.v.count1)
    local id = target and nb.frame.order[target]
    local win = id and editor.open(nb, id)
    if not win then return end
    local last = api.nvim_buf_line_count(0)
    if last == 1 and api.nvim_get_current_line() == "" then return vim.cmd.startinsert() end
    api.nvim_win_set_cursor(win, { below and 1 or last, 0 })
    -- Run the native open-line command before any pending typing, with cell indentation and undo.
    api.nvim_feedkeys(below and "O" or "o", "ni", false)
  end
  map("o", function() open_line(true) end, "Open a new first line in this cell")
  map("O", function() open_line(false) end, "Open a new last line in the cell above")

  local function below_last_output() vim.cmd("normal! Gzb") end
  for key, delta in pairs({ j = 1, k = -1, ["]c"] = 1, ["[c"] = -1 }) do
    map(key, function()
      local target = target_index(delta * vim.v.count1)
      if not target then return end
      local order = nb.frame.order
      if key == "j" and target > #order then return below_last_output() end
      nb:select(order[math.max(1, math.min(target, #order))], api.nvim_get_current_win())
    end, "Select a cell")
  end
  vim.keymap.set("n", "<Down>", "j", { buffer = buf, remap = true, desc = "marimo: Next cell or output line (j)" })
  vim.keymap.set("n", "<Up>", "k", { buffer = buf, remap = true, desc = "marimo: Previous cell or output line (k)" })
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

  -- Keep Vim's actual linewise selection on the two outer cell edges.
  local function select_cells(delta)
    local anchor_row = vim.fn.line("v")
    local anchor = nb:at(anchor_row)
    local _, index = nb:at(vim.fn.line("."))
    if not anchor or not index then return end
    local spans = nb.frame.spans
    local target = spans[math.max(1, math.min(#spans, index + delta))]
    -- For a single cell keep the cursor on its header, even if it fills the window.
    local forward = target.header > anchor.header
    local start = forward and anchor.header or anchor.bottom
    if anchor_row ~= start then
      api.nvim_win_set_cursor(0, { start, 0 })
      vim.cmd("normal! o") -- leave the anchor on this edge
    end
    api.nvim_win_set_cursor(0, { forward and target.bottom or target.header, 0 })
  end
  map("V", function()
    local delta = vim.v.count1 - 1
    vim.cmd("normal! V")
    select_cells(delta)
  end, "Select whole cells")
  for key, step in pairs({ j = 1, k = -1 }) do
    map(key, function()
      if vim.fn.mode() == "V" then return select_cells(step * vim.v.count1) end
      vim.cmd("normal! " .. vim.v.count1 .. key)
    end, "Extend a linewise selection by cells", "x")
  end

  bind_cell_edits(nb, buf, map, current)
  inherit_rename(nb, buf, group)
end

--- Keys for a cell buffer, shown in the editor window.
---@param nb marimo.ui.Notebook
---@param id string
---@param buf integer
function M.cell(nb, id, buf)
  local editor = require("marimo.ui.editor")
  local function current() return id end
  common(nb, buf, current)
  bind_run(nb, buf, current, function() return { id } end, { "n", "i" })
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

  -- Neovim starts a directional window motion from a float by going back to
  -- its parent. Start at the notebook so one motion reaches the right split.
  api.nvim_buf_call(buf, function()
    for _, key in ipairs({ "<C-w>l", "<C-w><C-l>", "<C-w><Right>" }) do
      if vim.fn.mapcheck(key, "n") == "" then
        map("n", key, function()
          if nb.minimap and nb.float and nb.float.win == api.nvim_get_current_win() and nb.minimap.source_win == nb.float.parent then
            return "<Cmd>MarimoNotebook<CR>" .. key
          end
          return key
        end, { expr = true, desc = "Move to the window on the right" })
      end
    end
  end)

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
