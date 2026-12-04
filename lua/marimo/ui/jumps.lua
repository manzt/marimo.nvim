-- Where a jump out of a cell goes, and the way back.
--
-- A language server sends the user to other documents: a definition in a
-- file, a name's other uses in other cells. Neovim puts whatever it is sent
-- to in the current window, and in a cell that window is the cell's frame:
-- a float over the notebook, as tall as the cell, where none of a cell's
-- keys work on another buffer. 'winfixbuf' would keep the frame the cell's,
-- but by refusing the jump. So the buffer is let in, and a tick later is
-- shown where it belongs. `:edit`, Ctrl-^ and `:bnext` in a cell go the
-- same way.
--
--   ANOTHER CELL of the notebook opens in the editor. The window is the
--   same one, so its tag stack and jumplist lead back: Ctrl-T and Ctrl-O
--   return to the cell left, where it was left.
--
--   ANYTHING ELSE takes the notebook's window, and the editor closes. The
--   notebook is where to come back to, so before it goes it is put on that
--   window's jumplist, and on its tag stack when the jump was one a tag
--   stack records. Ctrl-O and Ctrl-T then show the notebook again, and
--   showing it opens the cell again, with the cursor where it was.
--
-- While the notebook is away like this it stays attached, though a clean
-- notebook otherwise detaches when it leaves its last window.
--
-- A server also names cells that have no buffer: a jump goes to one, and a
-- rename edits every cell that uses the name. Neovim makes a buffer for any
-- name it is sent, and `M.adopt` makes that buffer the cell's own, as if
-- the cell had been opened. The jump then lands on the line it meant, and
-- the edit is a change to the cell like any typed in it.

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

--- A picker can put a cell directly in the window that showed the notebook.
--- Let the jump set its cursor first, then open that position over the notebook.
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
    local editor = require("marimo.ui.editor").open(nb, id)
    if editor then put_cursor(editor, cursor) end
  end)
end

--- The editor goes on to another cell.
---@param nb marimo.ui.Notebook
---@param id string
---@param buf integer The buffer that was put in the editor's window.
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
  if nb.editors[id] == nil then pcall(api.nvim_buf_delete, buf, { force = true }) end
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
  if not misplaced() then return end
  vim.schedule(function()
    local still, own = misplaced()
    if not still then return end
    local cursor = api.nvim_win_get_cursor(nb.float.win)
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
