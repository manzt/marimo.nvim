-- Route jumps between the notebook, its floating cell editor, and other buffers.
--
-- A picker jump from the notebook to one of its editable cells opens the
-- cell editor at the destination. Jumps between cells reuse the editor
-- window, so its jumplist and tag stack can take the user back.
--
-- A jump to a file opens it in the notebook's window. Commands such as
-- `:edit` and `:bnext` can also open another buffer there. The notebook
-- stays attached. Returning with Ctrl-O, or Ctrl-T after a tag jump,
-- reopens the cell at its saved cursor position.
--
-- An LSP jump or workspace edit can also target an unopened cell URI.
-- Neovim creates the buffer and `adopt` fills it with the cell's source.

local Msg = require("marimo.app.msg")
local uri = require("marimo.lib.uri")

local api = vim.api

local M = {}

---@class marimo.ui.Away The notebook left its window for a jump out of a cell.
---@field id string The cell the user was in.
---@field cursor? integer[] Where in it.

--- Where the cursor was in a buffer when its window last went on to another.
---@param buf integer
---@return integer[]?
local function left_at(buf)
  local mark = api.nvim_buf_get_mark(buf, '"')
  return mark[1] > 0 and mark or nil
end

---@param win integer
---@param cursor integer[]
local function put_cursor(win, cursor)
  local row = math.min(cursor[1], api.nvim_buf_line_count(api.nvim_win_get_buf(win)))
  pcall(api.nvim_win_set_cursor, win, { row, cursor[2] })
end

--- A picker or location list can return to the notebook window and then set
--- its cursor on a source line. Open that location once the jump is complete.
---@param nb marimo.ui.Notebook
function M.entered_notebook(nb)
  local win = api.nvim_get_current_win()
  local before = api.nvim_win_get_cursor(win)
  local mark = vim.fn.getpos("''")
  vim.schedule(function()
    if api.nvim_get_current_win() ~= win or api.nvim_get_current_buf() ~= nb.buf or nb.float or vim.fn.mode() ~= "n" then return end
    local pos = api.nvim_win_get_cursor(win)
    -- A picker can select the current position. Its jump updates the previous
    -- context mark, while cancelling the picker leaves both positions alone.
    if vim.deep_equal(pos, before) and vim.deep_equal(mark, vim.fn.getpos("''")) then return end
    -- The picker already recorded the jump. Opening the editor must not put
    -- the cell's header between the destination and the origin in Ctrl-O.
    if nb:source_at(pos) then vim.cmd.MarimoEdit({ mods = { keepjumps = true } }) end
  end)
end

--- Handle BufLeave in the notebook buffer. A picker sets the destination
--- buffer before it positions the cursor. After the jump finishes, open the
--- destination cell over the notebook if the same window still has focus.
---@param nb marimo.ui.Notebook
function M.left_notebook(nb)
  local win = api.nvim_get_current_win()
  if api.nvim_win_get_config(win).relative ~= "" then return end
  vim.schedule(function()
    if nb.program.stopped or api.nvim_get_current_win() ~= win then return end
    local buf = api.nvim_win_get_buf(win)
    local id = uri.cell_id(nb.uri, api.nvim_buf_get_name(buf))
    local cell = id and nb.frame and nb.frame.cells[id]
    if not cell or not cell.editable then return end
    local cursor = api.nvim_win_get_cursor(win)
    api.nvim_win_set_buf(win, nb.buf)
    local editor_win = require("marimo.ui.editor").open(nb, id)
    if editor_win then put_cursor(editor_win, cursor) end
  end)
end

--- The editor goes on to another cell.
---@param nb marimo.ui.Notebook
---@param id string
---@param buf integer? The cell URI buffer that was put in the editor's window.
---@param cursor integer[] Where the jump put the cursor.
---@param own? marimo.ui.Editor The cell that was left.
local function to_cell(nb, id, buf, cursor, own)
  local editor = require("marimo.ui.editor")
  local parent = nb.float.parent
  local left = own and left_at(own.buf)
  local win = nb.frame.cells[id].editable and editor.open(nb, id)
  if own and left then own.cursor = left end -- moving on recorded where the jump landed, not where the user was
  if win then return put_cursor(win, cursor) end
  -- A cell that cannot be opened is shown on the notebook.
  editor.close(nb)
  if buf and nb.editors[id] == nil then pcall(api.nvim_buf_delete, buf, { force = true }) end
  if api.nvim_win_is_valid(parent) then nb:select(id, parent) end
end

--- A buffer that is no cell of this notebook takes the notebook's window.
---@param nb marimo.ui.Notebook
---@param buf integer
---@param cursor integer[]
---@param own? marimo.ui.Editor The cell that was left.
local function to_file(nb, buf, cursor, own)
  local float = nb.float
  if not float then return end
  local parent, id = float.parent, float.id
  local stack = vim.fn.gettagstack(float.win)
  local tag = stack.items[stack.curidx - 1]
  local tagged = own and tag and tag.from and tag.from[1] == own.buf
  require("marimo.ui.editor").close(nb) -- which puts the notebook's cursor on the cell
  if not api.nvim_win_is_valid(parent) or not api.nvim_buf_is_valid(buf) or api.nvim_win_get_buf(parent) ~= nb.buf then return end
  api.nvim_set_current_win(parent)
  nb.away = { id = id, cursor = own and left_at(own.buf) }
  local at = api.nvim_win_get_cursor(parent)
  vim.cmd("normal! m'")
  api.nvim_win_set_buf(parent, buf)
  put_cursor(parent, cursor)
  -- The tag stack that says where the jump came from went with the
  -- editor's window, and named the cell's buffer. This window's says the
  -- notebook.
  if tagged then vim.fn.settagstack(parent, { items = { { tagname = tag.tagname, from = { nb.buf, at[1], at[2] + 1, 0 } } } }, "t") end
end

--- A buffer was shown in a window. If it is in the editor's window and is
--- not the editor's cell, it is moved to where it belongs: a tick later, so
--- that whoever put it there has also put the cursor where it wanted it.
---@param nb marimo.ui.Notebook
---@param buf integer
function M.entered(nb, buf)
  local function misplaced()
    local float = nb.float
    if not float or not api.nvim_win_is_valid(float.win) or api.nvim_win_get_buf(float.win) ~= buf then return false end
    local own = nb.editors[float.id]
    return not (own and own.buf == buf), own
  end
  local moved, previous = misplaced()
  if not moved then return end
  if buf == nb.buf and previous then
    -- A picker may record this position in the jumplist before it sets the
    -- destination. Keep that entry at the source position the user left.
    local span = nb.frame and nb.frame.by_id[nb.float.id]
    local pos = left_at(previous.buf)
    if span and pos then put_cursor(nb.float.win, { span.first + pos[1] - 1, pos[2] }) end
  end
  vim.schedule(function()
    local still, own = misplaced()
    if not still then return end
    local cursor = api.nvim_win_get_cursor(nb.float.win)
    if buf == nb.buf then
      local id, pos = nb:source_at(cursor)
      if id and pos then return to_cell(nb, id, nil, pos, own) end
      local parent = nb.float.parent
      require("marimo.ui.editor").close(nb)
      return put_cursor(parent, cursor)
    end
    local id = uri.cell_id(nb.uri, api.nvim_buf_get_name(buf))
    if id and nb.frame and nb.frame.cells[id] then return to_cell(nb, id, buf, cursor, own) end
    to_file(nb, buf, cursor, own)
  end)
end

--- The notebook is shown again. If a jump took it from its window, the
--- cell the user was in opens again, where they were in it.
---@param nb marimo.ui.Notebook
function M.returned(nb)
  local away = nb.away
  if not away then return end
  nb.away = nil
  vim.schedule(function()
    local win = api.nvim_get_current_win()
    if nb.float or not api.nvim_buf_is_valid(nb.buf) or api.nvim_win_get_buf(win) ~= nb.buf then return end
    local cell = nb.frame and nb.frame.cells[away.id]
    if not cell or not cell.editable then return end
    local shown = require("marimo.ui.editor").open(nb, away.id)
    if shown and away.cursor then put_cursor(shown, away.cursor) end
  end)
end

--- Neovim is loading a buffer under a name. If the name is a cell's and the
--- cell has no buffer, this one becomes the cell's. A cell that cannot be
--- edited gets its text and nothing else.
---@param nb marimo.ui.Notebook
---@param buf integer
function M.adopt(nb, buf)
  local id = uri.cell_id(nb.uri, api.nvim_buf_get_name(buf))
  if not id or not nb.frame or nb.editors[id] then return end
  local span = nb.frame.by_id[id]
  if not span then return end
  if nb.frame.cells[id].editable then
    nb.program:dispatch(Msg.opened_editor(id))
    require("marimo.ui.editor").adopt(nb, id, table.concat(span.lines, "\n"), buf)
    return
  end
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].swapfile = false
  api.nvim_buf_set_lines(buf, 0, -1, false, span.lines)
  vim.bo[buf].modified = false
end

return M
