-- The cell editor: a floating window over the notebook, holding one buffer
-- per cell.
--
-- Each cell buffer keeps its own undo history and cursor. Text flows both
-- ways: a keystroke is reported from `on_lines` at once and sent to the host
-- at the next pause, and `sync` writes the model's draft back whenever the
-- host changes the cell.

local api = vim.api
local Msg = require("marimo.app.msg")
local text = require("marimo.lib.text")
local statusline = require("marimo.ui.statusline")
local uri = require("marimo.lib.uri")

local M = {}

--- How long the user must stop editing before the loop is told.
M.pause_ms = 650

---@class marimo.ui.Editor A cell's buffer.
---@field buf integer
---@field cursor? integer[] Where the cursor was when the cell was last left.
---@field applying boolean This module is writing the buffer; ignore `on_lines`.

---@class marimo.ui.Float The open editor window.
---@field id string The cell it shows.
---@field win integer
---@field parent integer The notebook window it floats over.
---@field geometry table The window config last applied.
---@field watch? integer The autocommand that notices the window close.
---@field lines? integer
---@field parent_height? integer
---@field first? integer

local function source(buf) return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end

--- Replace a cell buffer's text with minimal edits, keeping each cursor on
--- the line it was on.
---@param cell marimo.ui.Editor
---@param code string
local function write(cell, code)
  local old, new = api.nvim_buf_get_lines(cell.buf, 0, -1, false), text.lines(code)
  local hunks = text.hunks(old, new)
  if #hunks == 0 then return end
  local cursors = {}
  for _, win in ipairs(vim.fn.win_findbuf(cell.buf)) do
    local pos = api.nvim_win_get_cursor(win)
    local row = math.max(1, math.min(#new, 1 + text.translate(pos[1] - 1, hunks)))
    cursors[win] = { row, math.min(#new[row], pos[2]) }
  end
  cell.applying = true
  local ok, err = pcall(function()
    -- Setting 'undolevels' closes the undo step in progress, so `u` takes
    -- this change back on its own and not along with the user's last edit.
    api.nvim_buf_call(cell.buf, function() vim.bo.undolevels = vim.bo.undolevels end)
    for i = #hunks, 1, -1 do
      api.nvim_buf_set_lines(cell.buf, hunks[i].start, hunks[i].stop, false, hunks[i].lines)
    end
  end)
  cell.applying = false
  if not ok then error(err, 0) end
  for win, pos in pairs(cursors) do
    api.nvim_win_set_cursor(win, pos)
  end
end

--- Bring every cell buffer in line with its draft.
---@param nb marimo.ui.Notebook
---@param drafts table<string, marimo.Draft>
function M.sync(nb, drafts)
  for id, cell in pairs(nb.editors) do
    local draft = drafts[id]
    if draft and api.nvim_buf_is_valid(cell.buf) and source(cell.buf) ~= draft.text then
      -- If the editor forbids the write right now, the next message retries.
      pcall(write, cell, draft.text)
    end
  end
end

---@param nb marimo.ui.Notebook
---@param id string
---@param step integer
---@return string?
local function neighbor(nb, id, step)
  local spans = nb.frame and nb.frame.spans or {}
  for index, span in ipairs(spans) do
    if span.id == id then return spans[math.max(1, math.min(#spans, index + step))].id end
  end
end

--- Position the editor over the preview so the source and gutter stay aligned.
---@param nb marimo.ui.Notebook
---@param parent integer
---@param span marimo.Span
---@param buf integer Cell buffer.
---@return table config
local function geometry(nb, parent, span, buf)
  local info = vim.fn.getwininfo(parent)[1]
  local screen = vim.fn.screenpos(parent, span.first, 1)
  local lines = api.nvim_buf_line_count(buf)
  local row = math.max(0, screen.row - info.winrow - info.winbar)
  if span.first > info.botline then row = info.height - 1 end
  local height = math.min(lines, math.max(1, info.height - row))
  local gutter_width = nb:number_column_width(parent) + 2 -- the left edge and its space
  -- After a line is added or removed, textoff can shrink until the next
  -- redraw. Keep the notebook's fold and sign columns visible throughout.
  local fold_sign_width = api.nvim_eval_statusline("%C%s", { winid = parent, use_statuscol_lnum = span.first }).width
  local col = math.max(fold_sign_width, info.textoff - gutter_width)
  return {
    relative = "win",
    win = parent,
    zindex = (api.nvim_win_get_config(parent).zindex or 0) + 1,
    row = row,
    col = col,
    anchor = "NW",
    width = math.max(1, info.width - col - 1),
    height = height,
  }
end

--- Note that the editor window is gone, and select the cell it showed.
--- `WinClosed` reports most closes, but not one made from inside another
--- autocommand, so whoever closes the window says so too.
---@param nb marimo.ui.Notebook
---@param win integer
local function gone(nb, win)
  local float = nb.float
  if not float or float.win ~= win then return end
  nb.float = nil
  pcall(api.nvim_del_autocmd, float.watch)
  if api.nvim_win_is_valid(float.parent) and api.nvim_win_get_buf(float.parent) == nb.buf then nb:select(float.id, float.parent) end
  vim.schedule(function() nb:reselect() end)
end

--- Close the editor window, returning to the notebook.
---@param nb marimo.ui.Notebook
function M.close(nb)
  local float = nb.float
  if not float then return end
  if api.nvim_win_is_valid(float.win) then
    -- Insert mode would carry over into the notebook, which takes no text.
    if api.nvim_get_current_win() == float.win and vim.fn.mode():find("^[iR]") then vim.cmd.stopinsert() end
    api.nvim_win_close(float.win, true)
  end
  gone(nb, float.win)
end

--- Go from a cell to the notebook, on that cell. The editor window closes;
--- a window the user made for the cell (`:split`, Ctrl-W T) is left alone.
---@param nb marimo.ui.Notebook
---@param id string
function M.leave(nb, id)
  local win = api.nvim_get_current_win()
  if nb.float and nb.float.win == win then return M.close(nb) end
  if not api.nvim_buf_is_valid(nb.buf) then return require("marimo.effects").notify("This cell's notebook is closed") end
  local target
  for _, candidate in ipairs(vim.fn.win_findbuf(nb.buf)) do
    if api.nvim_win_get_tabpage(candidate) == api.nvim_get_current_tabpage() then target = target or candidate end
  end
  if target then
    api.nvim_set_current_win(target)
  else
    target = win
    vim.wo[win].winfixbuf = false
    api.nvim_win_set_buf(win, nb.buf)
  end
  nb:select(id, target)
end

--- Keep the editor over its cell as the notebook scrolls or the cell grows.
---@param nb marimo.ui.Notebook
function M.position(nb)
  local float = nb.float
  if not float or not api.nvim_win_is_valid(float.win) then return end
  local span = nb.frame and nb.frame.by_id[float.id]
  if not api.nvim_win_is_valid(float.parent) or api.nvim_win_get_buf(float.parent) ~= nb.buf then return M.close(nb) end
  if not span then
    -- The cell is gone. If the user is typing in it, the window stays until
    -- they stop: closing it now would hand the keys they type next to the
    -- notebook, where `dd` deletes a cell.
    if api.nvim_get_current_win() == float.win and vim.fn.mode():find("^[iR]") then return end
    return M.close(nb)
  end
  local height = api.nvim_win_get_height(float.parent)
  if float.lines ~= #span.lines or float.parent_height ~= height or float.first ~= span.first then
    nb:reveal(float.parent, span)
    float.lines, float.parent_height, float.first = #span.lines, height, span.first
  end
  local config = geometry(nb, float.parent, span, nb.editors[float.id].buf)
  if not vim.deep_equal(float.geometry, config) then
    api.nvim_win_set_config(float.win, config)
    float.geometry = config
    if config.height >= #span.lines then
      api.nvim_win_call(float.win, function() vim.fn.winrestview({ topline = 1, skipcol = 0 }) end)
    end
  end
end

--- Note that the user edited, and report once they have stopped for a moment.
--- The loop sends edits to the host on that report, not on every keystroke.
---@param nb marimo.ui.Notebook
local function touched(nb)
  nb.pause = nb.pause or assert(vim.uv.new_timer())
  nb.pause:stop()
  nb.pause:start(M.pause_ms, 0, vim.schedule_wrap(function() nb.program:dispatch(Msg.paused_editing()) end))
end

--- Create the buffer for a cell, or make the cell's buffer of one Neovim
--- has just made under the cell's name.
---@param nb marimo.ui.Notebook
---@param id string
---@param code string
---@param buf? integer A buffer that already has the cell's name.
---@return marimo.ui.Editor
local function create(nb, id, code, buf)
  local name = uri.cell(nb.uri, id)
  if not buf then
    -- A draft kept from an earlier attachment still holds this name. It may
    -- carry unsent work, so move it aside rather than write over it.
    local kept = uri.buffer(name)
    if kept then api.nvim_buf_set_name(kept, ("%s.kept-%d"):format(name, kept)) end
    buf = api.nvim_create_buf(false, false)
  end
  local cell = { buf = buf, applying = false }
  nb.editors[id] = cell
  vim.b[cell.buf].marimo_status = vim.b[nb.buf].marimo_status -- a statusline reads it from whichever buffer is current
  vim.b[cell.buf].marimo_kernel_status = vim.b[nb.buf].marimo_kernel_status
  statusline.attach(buf, nb.program.model.book.path)
  vim.bo[buf].swapfile = false
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "hide"
  if api.nvim_buf_get_name(buf) ~= name then api.nvim_buf_set_name(buf, name) end
  local undolevels = vim.bo[buf].undolevels
  vim.bo[buf].undolevels = -1 -- loading the source is not an undoable edit
  api.nvim_buf_set_lines(buf, 0, -1, false, text.lines(code))
  vim.bo[buf].undolevels = undolevels
  vim.bo[buf].modified = false
  require("marimo.ui.keymaps").cell(nb, id, buf)
  vim.bo[buf].filetype = "python"

  local program = nb.program
  api.nvim_buf_attach(buf, false, {
    on_lines = function()
      if cell.applying then return end
      program:dispatch(Msg.changed_draft(id, source(buf)), true)
      -- In Insert mode too: other clients see the text at each pause, and
      -- an edit of theirs based on older text is refused by the host.
      touched(nb)
    end,
  })
  local function on(event, callback) api.nvim_create_autocmd(event, { buffer = buf, callback = callback }) end
  -- The loop holds the host's changes to a cell back while it is typed in.
  local function typing() return api.nvim_get_current_buf() == buf and vim.fn.mode():find("^[iR]") ~= nil end
  on("InsertEnter", function() program:dispatch(Msg.began_typing(id)) end)
  on("BufEnter", function() -- the editor moved to this cell without leaving Insert mode
    if typing() then program:dispatch(Msg.began_typing(id)) end
  end)
  on("InsertLeave", function()
    -- A tick later, so what was held lands in an undo step of its own.
    vim.schedule(function()
      if not typing() then program:dispatch(Msg.stopped_typing(id)) end
    end)
  end)
  on("BufWriteCmd", function()
    local draft = nb.frame and nb.frame.drafts[id]
    if draft and draft.orphan then error("marimo: cell was removed on the host; copy this draft to keep it", 0) end
    nb:save(vim.v.cmdbang == 1 and id or nil)
  end)
  on("WinLeave", function()
    if nb.float and nb.float.id == id and api.nvim_get_current_win() == nb.float.win then
      cell.cursor = api.nvim_win_get_cursor(nb.float.win)
    end
  end)
  -- Once the windows settle, draw diagnostics in the buffer that now owns them.
  on("BufWinEnter", function() program:schedule_render() end)
  on("BufWinLeave", function()
    program:schedule_render()
    nb:left()
  end)
  on("BufWipeout", function() nb.editors[id] = nil end)
  require("marimo.ui.popup").install()
  require("marimo.ui.lsp").attach(nb, buf)
  return cell
end

--- Make a buffer Neovim made under a cell's name the cell's own.
M.adopt = create

--- Show a cell in the editor window, opening the window if needed.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
---@param id string
local function show(nb, frame, id)
  if nb.float and not (api.nvim_win_is_valid(nb.float.win) and api.nvim_win_is_valid(nb.float.parent)) then M.close(nb) end
  -- There is one editor, and it is where the user is: asked for from another
  -- window of the notebook, it moves there.
  local here = api.nvim_get_current_win()
  if nb.float and here ~= nb.float.win and here ~= nb.float.parent and api.nvim_win_get_buf(here) == nb.buf then M.close(nb) end
  local span, draft, float = frame.by_id[id], frame.drafts[id], nb.float
  local parent = float and float.parent or nb:window()
  if not span or not draft or not parent then return end
  if float then nb.editors[float.id].cursor = api.nvim_win_get_cursor(float.win) end
  local pos = api.nvim_win_get_cursor(parent)
  api.nvim_win_call(parent, function()
    api.nvim_win_set_cursor(parent, { span.header, 0 })
    if vim.fn.foldclosed(span.header) ~= -1 then vim.cmd("normal! zo") end
  end)
  nb:reveal(parent, span)
  local cell = nb.editors[id] or create(nb, id, draft.text)
  local config = geometry(nb, parent, span, cell.buf)
  local win
  if float then
    win = float.win
    api.nvim_win_set_config(win, config) -- resize first, so the buffer arrives in a window that fits it
    if api.nvim_win_get_buf(win) == nb.buf then
      -- A picker put the overview in the float on its way to this cell.
      -- Recording that intermediate position makes Ctrl-O repeat the jump.
      api.nvim_win_call(win, function() vim.cmd.buffer({ args = { tostring(cell.buf) }, mods = { keepjumps = true } }) end)
    else
      api.nvim_win_set_buf(win, cell.buf)
    end
    float.id, float.geometry = id, config
  else
    win = api.nvim_open_win(cell.buf, true, vim.tbl_extend("force", config, { style = "minimal", border = "none" }))
    local float = { id = id, win = win, parent = parent, geometry = config } ---@type marimo.ui.Float
    float.watch = api.nvim_create_autocmd("WinClosed", {
      pattern = tostring(win),
      once = true,
      callback = function() gone(nb, win) end,
    })
    nb.float = float
  end
  local parent_wo, wo = vim.wo[parent], vim.wo[win][0]
  -- A minimal float resets its local statusline after BufWinEnter.
  statusline.show(win)
  wo.winhighlight, wo.scrolloff = "NormalFloat:Normal", 0
  wo.wrap, wo.signcolumn = false, "no"
  wo.number, wo.relativenumber = parent_wo.number, parent_wo.relativenumber
  wo.numberwidth = parent_wo.numberwidth
  wo.statuscolumn = parent_wo.statuscolumn
  -- Not 'winfixbuf': it would refuse a jump to a definition outright. A
  -- buffer that lands in the frame is moved to where it belongs (`ui/jumps.lua`).
  -- A search or diagnostic can place the notebook cursor inside the source.
  -- Entering from there takes precedence over the cell's remembered cursor.
  local target, at = nb:source_at(pos)
  local cursor = here == parent and target == id and at or cell.cursor
  if not cursor then cursor = { float and 1 or math.max(1, pos[1] - span.first + 1), 0 } end
  api.nvim_win_set_cursor(win, { math.min(cursor[1], api.nvim_buf_line_count(cell.buf)), cursor[2] })
  -- Switching buffers restores the scroll position the cell was left with,
  -- which may have been set in a shorter window. A cell that fits shows whole.
  if config.height >= api.nvim_buf_line_count(cell.buf) then
    api.nvim_win_call(win, function() vim.fn.winrestview({ topline = 1, skipcol = 0 }) end)
  end
end

--- Make the editor window match the frame.
---@param nb marimo.ui.Notebook
---@param frame marimo.Frame
function M.draw(nb, frame)
  for id, cell in pairs(nb.editors) do
    local draft = frame.drafts[id]
    if draft and api.nvim_buf_is_valid(cell.buf) then
      vim.bo[cell.buf].modified = draft.modified
      -- A draft whose cell the host deleted stays reachable with :buffer.
      if draft.orphan then vim.bo[cell.buf].buflisted = true end
    elseif api.nvim_buf_is_valid(cell.buf) and not frame.cells[id] then
      vim.bo[cell.buf].modified = false -- the user removed the cell; undo holds its text
    end
  end
  if nb.float then M.position(nb) end -- closes the editor if its cell is gone
end

--- Open a cell for editing, now.
---@param nb marimo.ui.Notebook
---@param id string?
---@param insert? boolean Start in Insert mode.
---@return integer? win The editor window, if the cell opened.
function M.open(nb, id, insert)
  local cell = id and nb.frame and nb.frame.cells[id]
  if not id or not cell or not cell.editable then
    require("marimo.effects").notify("No editable cell selected")
    return
  end
  nb.program:dispatch(Msg.opened_editor(id))
  nb.program:render() -- the frame now carries the cell's draft
  show(nb, nb.frame, id)
  local float = nb.float
  if not float or float.id ~= id then return end
  nb:reselect()
  if insert then vim.cmd.startinsert() end
  return float.win
end

--- How many of `count` vertical steps fit in the current cell. A closed fold
--- is one step.
local function steps_available(step, count)
  local row, last = vim.fn.line("."), vim.fn.line("$")
  for moved = 0, count - 1 do
    local fold = step == 1 and vim.fn.foldclosedend(row) or vim.fn.foldclosed(row)
    row = (fold == -1 and row or fold) + step
    if row < 1 or row > last then return moved end
  end
  return count
end

--- `j` and `k` in a cell: move through its lines, then on into the next cell.
---@param nb marimo.ui.Notebook
---@param step 1|-1
function M.move_lines(nb, step)
  local key, remaining = step == 1 and "j" or "k", vim.v.count1
  if not nb.float or nb.float.win ~= api.nvim_get_current_win() then return vim.cmd("normal! " .. remaining .. key) end
  local want = vim.fn.getcurpos()[5]
  while remaining > 0 do
    local moved = steps_available(step, remaining)
    if moved > 0 then vim.cmd("normal! " .. moved .. key) end
    if moved == remaining then return end
    local id = nb.float.id
    local target = neighbor(nb, id, step)
    if not target or target == id or not M.open(nb, target) then return end
    local row = step == 1 and 1 or vim.fn.line("$")
    vim.fn.cursor({ row, math.max(1, vim.fn.virtcol2col(0, row, want)), 0, want })
    remaining = remaining - moved - 1
  end
end

--- `[[`, `]]`, `[]`, `][`: treat cells as consecutive sections.
---@param nb marimo.ui.Notebook
---@param id string
---@param key "[["|"]]"|"[]"|"]["
function M.section_motion(nb, id, key)
  local forward, to_end = key:sub(1, 1) == "]", key == "][" or key == "[]"
  local row, last = vim.fn.line("."), vim.fn.line("$")
  local count = vim.v.count1
  -- From the middle of a cell, the first step reaches that cell's own edge.
  local own_edge = (key == "[[" and row > 1) or (key == "][" and row < last)
  if own_edge then count = count - 1 end
  if count > 0 then
    local target = neighbor(nb, id, forward and count or -count)
    if target == id and not own_edge then return end
    if target ~= id and not M.open(nb, target) then return end
  end
  vim.cmd(to_end and "normal! G" or "normal! gg")
end

--- Jump to a neighbouring cell, resuming at its remembered cursor.
---@param nb marimo.ui.Notebook
---@param id string
---@param step integer
function M.jump(nb, id, step)
  local target = neighbor(nb, id, step)
  if target and target ~= id then M.open(nb, target) end
end

return M
