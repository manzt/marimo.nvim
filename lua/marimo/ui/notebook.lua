-- Show cell source and output together in a read-only notebook buffer.
--
-- The status column draws each cell's line numbers and left edge. Extmarks
-- draw the remaining edges, signs, and highlights. The floating cell editor
-- in ui/editor.lua uses the same gutter while the user edits the source.

local api = vim.api
local Msg = require("marimo.app.msg")
local diagnostics = require("marimo.ui.diagnostics")
local editor = require("marimo.ui.editor")
local images = require("marimo.ui.images")
local output = require("marimo.ui.output")
local jumps = require("marimo.ui.jumps")
local statusline = require("marimo.ui.statusline")
local lsp = require("marimo.ui.lsp")
local keymaps = require("marimo.ui.keymaps")
local minimap = require("marimo.ui.minimap")
local text = require("marimo.lib.text")
local uri = require("marimo.lib.uri")

local M = {}

M.run_label = "▶ Run"

--- How long a key that changes cells waits for the host to answer.
M.await_ms = 3000

--- How long a cell's source or inputs must have been changed before its
--- frame says it needs a run. The run that replaces its result is often
--- queued within moments, and the frame would flash in between.
M.stale_delay_ms = 200

--- The colour halfway between two, as highlight colour numbers.
---@param a integer
---@param b integer
---@return integer
local function mix(a, b)
  local function channel(shift) return math.floor((bit.band(bit.rshift(a, shift), 0xff) + bit.band(bit.rshift(b, shift), 0xff)) / 2) end
  return bit.bor(bit.lshift(channel(16), 16), bit.lshift(channel(8), 8), channel(0))
end

--- Define default highlights for notebook frames and the minimap. Frame
--- borders take only the theme's foreground color. The sidebar marks its
--- selected row with CursorLine and uses separate groups for paths and errors.
local function define_highlights()
  local border = api.nvim_get_hl(0, { name = "FloatBorder", link = false })
  api.nvim_set_hl(0, "MarimoCellBorder", { default = true, link = "NonText" })
  api.nvim_set_hl(0, "MarimoCellBorderSelected", border.fg and { default = true, fg = border.fg } or { default = true, link = "Function" })
  api.nvim_set_hl(0, "MarimoCellName", { default = true, link = "Normal" })
  api.nvim_set_hl(0, "MarimoRun", { default = true, link = "Special" })
  api.nvim_set_hl(0, "MarimoMinimapAccent", { default = true, link = "Function" })
  api.nvim_set_hl(0, "MarimoMinimapMuted", { default = true, link = "Comment" })
  api.nvim_set_hl(0, "MarimoMinimapSelected", { default = true, link = "CursorLine" })
  api.nvim_set_hl(0, "MarimoMinimapError", { default = true, link = "DiagnosticError" })
  api.nvim_set_hl(0, "MarimoStale", { default = true, link = "DiagnosticWarn" })
  local plain = api.nvim_get_hl(0, { name = "MarimoCellBorder", link = false })
  for group, source in pairs({ MarimoCellBorderStale = "MarimoStale", MarimoCellBorderError = "DiagnosticError" }) do
    local accent = api.nvim_get_hl(0, { name = source, link = false })
    local full = accent.fg and { default = true, fg = accent.fg, ctermfg = accent.ctermfg } or { default = true, link = source }
    local faint = accent.fg and plain.fg and { default = true, fg = mix(accent.fg, plain.fg), ctermfg = accent.ctermfg } or full
    api.nvim_set_hl(0, group .. "Selected", full)
    api.nvim_set_hl(0, group, faint)
  end
  api.nvim_set_hl(0, "MarimoChanged", { default = true, link = "DiagnosticInfo" })
end
define_highlights()
api.nvim_create_autocmd("ColorScheme", {
  group = api.nvim_create_augroup("marimo-highlights", { clear = true }),
  callback = define_highlights,
})

local marks = api.nvim_create_namespace("marimo-view")
local edges = api.nvim_create_namespace("marimo-cell-frames")

---@class marimo.Span Where one cell sits in the notebook buffer. Rows are 1-based.
---@field id string
---@field header integer The row of the frame's top edge.
---@field first integer The first source row.
---@field bottom integer The row of the frame's bottom edge; output follows it.
---@field last integer The blank row that separates this cell from the next.
---@field lines string[] The cell's source.
---@field output marimo.ui.OutputLayout

---@class marimo.Frame : marimo.NotebookView
---@field lines string[]
---@field framed_rows table<integer, marimo.Span> Maps one-based source and border rows to their cell. Output and spacer rows have no entry.
---@field line_number_digits integer Number of digits in the longest cell's last source line number.
---@field spans marimo.Span[]
---@field by_id table<string, marimo.Span>

---@class marimo.ui.Notebook
---@field program marimo.Program
---@field request_redraw fun() Queue a notebook redraw after terminal detection or image conversion.
---@field buf integer
---@field uri string
---@field frame? marimo.Frame The frame the buffer currently shows.
---@field selected? string The cell the user is on; its frame is highlighted.
---@field pause? uv.uv_timer_t Fires when the user stops editing for a moment.
---@field editors table<string, marimo.ui.Editor> Cell buffers, by cell id.
---@field served? marimo.ui.Served The notebook as its language servers have it.
---@field away? marimo.ui.Away A jump out of a cell took the notebook from its window. It stays attached until it is shown again.
---@field diagnosed table<integer, table<integer, vim.Diagnostic[]>> Published diagnostics and notebook previews from the previous draw, keyed by namespace and buffer.
---@field float? marimo.ui.Float The open cell editor.
---@field minimap? marimo.ui.Minimap The notebook's open dependency sidebar.
---@field stale table<string, true> The cells whose frame says they need a run.
---@field stale_since table<string, integer> When each cell that will soon say so began to need one, in milliseconds.
---@field stale_timer? uv.uv_timer_t Redraws when the next such cell is due.
---@field tick_pending? boolean A visible running cell has requested the next clock redraw.
local Notebook = {}
Notebook.__index = Notebook

--- Notebooks by buffer, for the decoration provider.
---@type table<integer, marimo.ui.Notebook>
local by_buf = setmetatable({}, { __mode = "v" })

--- The cell whose rows include `row`, and its position in notebook order.
---@param row integer
---@return marimo.Span?
---@return integer?
function Notebook:at(row)
  local spans = self.frame and self.frame.spans or {}
  for index, span in ipairs(spans) do
    if row >= span.header and row <= span.last then return span, index end
  end
  local last = spans[#spans]
  if last and row == last.last + 1 then return last, #spans end
end

--- Translate a notebook cursor position to a position in an editable cell.
--- Borders, output, and read-only cells have no editing destination.
---@param pos integer[] One-based row and zero-based byte column.
---@return string? id
---@return integer[]? cursor
function Notebook:source_at(pos)
  local span = self.frame and self.frame.framed_rows[pos[1]]
  if span and pos[1] >= span.first and pos[1] < span.bottom and self.frame.cells[span.id].editable then
    return span.id, { pos[1] - span.first + 1, pos[2] }
  end
end

--- Find a window showing the notebook. Prefer the current window, the parent
--- of the active cell editor, or the source window of the active minimap.
---@return integer?
function Notebook:window()
  local win = api.nvim_get_current_win()
  if self.float and win == self.float.win then win = self.float.parent end
  if self.minimap and win == self.minimap.win then win = self.minimap.source_win end
  if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == self.buf then return win end
  return vim.fn.win_findbuf(self.buf)[1]
end

--- The id of the cell the user is on: the one being edited, else the one
--- under the cursor.
---@return string?
function Notebook:current()
  if self.float then return self.float.id end
  local win = self:window()
  local span = win and self:at(api.nvim_win_get_cursor(win)[1])
  return span and span.id or self.selected
end

--- Display cells available for output: the narrowest window, less the frame.
---@return integer
function Notebook:width()
  local width = vim.o.columns
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    local info = vim.fn.getwininfo(win)[1]
    width = math.min(width, info.width - info.textoff)
  end
  return math.max(1, width - 3)
end

--- Where a row should be after the buffer changes to `future`.
---@param row integer
---@param previous marimo.Span[]
---@param future table<string, marimo.Span>
---@param line_count integer
local function carry_row(row, previous, future, line_count)
  local last = previous[#previous]
  if last and row == last.last + 1 then return line_count end
  for _, span in ipairs(previous) do
    if row >= span.header and row <= span.last then
      local dest = future[span.id]
      if dest then
        if row == span.header then return dest.header end
        if row == span.last then return dest.last end
        if row >= span.bottom then return math.min(dest.last - 1, dest.bottom + row - span.bottom) end
        return math.min(dest.bottom - 1, dest.first + text.translate(row - span.first, text.hunks(span.lines, dest.lines)))
      end
      break
    end
  end
  return math.min(row, line_count)
end

--- The fold level of the line being evaluated, for 'foldexpr'. A string
--- expression rather than a function value, which only Neovim 0.13 accepts.
---@return string
function M.foldexpr()
  local self = by_buf[api.nvim_get_current_buf()]
  local span = self and self:at(vim.v.lnum)
  if not span or vim.v.lnum > span.last then return "0" end
  return vim.v.lnum == span.header and ">1" or "1"
end

--- Measure the number column shared by the notebook and its cell editor.
---@param win integer Window whose numbering options apply.
---@return integer width Display columns including the trailing space, or zero when numbers are hidden.
function Notebook:number_column_width(win)
  local wo = vim.wo[win]
  return (wo.number or wo.relativenumber) and math.max(wo.numberwidth, self.frame.line_number_digits + 1) or 0
end

--- Format one row of Neovim's 'statuscolumn' for the notebook or its editor.
--- Numbering starts at one in each cell. Relative numbers follow the cursor
--- within that cell. Output, borders, and spacers have no line number.
---@param notebook_buf integer Notebook buffer ID embedded in the window's 'statuscolumn' expression.
---@return string format Neovim status column text with highlight groups.
function M.statuscolumn(notebook_buf)
  local nb = by_buf[notebook_buf]
  local frame = nb and nb.frame
  local editing = api.nvim_get_current_buf() ~= notebook_buf
  -- A cell split into a regular window can inherit the editor's status column.
  if not frame or (editing and (not nb.float or nb.float.win ~= api.nvim_get_current_win())) then
    return (vim.wo.number or vim.wo.relativenumber) and "%l " or ""
  end
  local row = vim.v.lnum
  local span = frame.framed_rows[row]
  if editing then span = frame.by_id[nb.float.id] end
  local width = nb:number_column_width(0)
  local blank = (" "):rep(width)
  if not span or vim.v.virtnum ~= 0 then return blank .. "  " end
  if not editing and (row == span.header or row == span.bottom) then
    if row == span.header and vim.fn.foldclosed(row) ~= -1 then return blank .. "  " end
    return blank .. "%#" .. nb:edge(span.id) .. "#" .. (row == span.header and "╭─" or "╰─")
  end
  local line = editing and row or row - span.header
  local changed = frame.cells[span.id].changed
  local edge = "%#" .. (changed and changed[line] and "MarimoChanged" or nb:edge(span.id)) .. "#│ "
  if width == 0 then return edge end
  local cursor = api.nvim_win_get_cursor(0)[1]
  local cursor_in_cell = editing or (cursor >= span.first and cursor < span.bottom)
  if vim.wo.relativenumber and cursor_in_cell and (cursor ~= row or not vim.wo.number) then
    line = vim.v.relnum
  end
  return string.format("%" .. (width - 1) .. "d ", line) .. edge
end

--- Configure the notebook window. Each cell folds from its header through
--- the gap below its output.
---@param win integer
function Notebook:fold(win)
  local wo = vim.wo[win][0]
  wo.foldmethod = "expr"
  wo.foldexpr = "v:lua.require'marimo.ui.notebook'.foldexpr()"
  wo.foldtext = [[getline(v:foldstart + 1) . '  ···']]
  wo.foldminlines = 0
  wo.foldlevel = 99
  wo.foldenable = true
  wo.signcolumn = "yes:1"
  wo.statuscolumn = [[%C%s%=%{%v:lua.require'marimo.ui.notebook'.statuscolumn(]] .. self.buf .. [[)%}]]
  wo.wrap = false
  wo.scrolloff = 0
  -- Keep the cursor inside the fixed frame when a long line scrolls sideways.
  wo.sidescrolloff = math.max(2, vim.wo[win].sidescrolloff)
end

---@param a marimo.Frame?
---@param b marimo.Frame
local function same_spans(a, b)
  if not a or #a.spans ~= #b.spans then return false end
  for i, span in ipairs(b.spans) do
    local old = a.spans[i]
    if old.id ~= span.id or old.bottom ~= span.bottom or old.last ~= span.last then return false end
  end
  return true
end

-- Keep output, including printed triple quotes, out of the notebook's Python syntax.
local function output_syntax(buf, spans)
  api.nvim_buf_call(buf, function()
    if vim.fn.hlexists("marimoOutputText") == 1 then vim.cmd("syntax clear marimoOutputText") end
    for _, span in ipairs(spans) do
      if span.last > span.bottom + 1 then
        vim.cmd(([[syntax match marimoOutputText /\%%>%dl\%%<%dl^.*/]]):format(span.bottom, span.last))
      end
    end
  end)
end

--- Make the buffer text match the frame, keeping each window's view on the
--- same cell and source line.
---@param frame marimo.Frame
function Notebook:layout(frame)
  local old = api.nvim_buf_get_lines(self.buf, 0, -1, false)
  local hunks = text.hunks(old, frame.lines)
  -- Moving a blank line between two cells can leave the text identical.
  local moved = not same_spans(self.frame, frame)
  if #hunks == 0 and not moved then return end
  local previous = self.frame and self.frame.spans or {}
  local views = {}
  for _, win in ipairs(vim.fn.win_findbuf(self.buf)) do
    views[win] = api.nvim_win_call(win, function()
      local saved = vim.fn.winsaveview()
      saved.lnum = carry_row(saved.lnum, previous, frame.by_id, #frame.lines)
      saved.topline = carry_row(saved.topline, previous, frame.by_id, #frame.lines)
      saved.col = math.min(saved.col, #frame.lines[saved.lnum])
      return saved
    end)
  end
  vim.bo[self.buf].modifiable = true
  for i = #hunks, 1, -1 do
    api.nvim_buf_set_lines(self.buf, hunks[i].start, hunks[i].stop, false, hunks[i].lines)
  end
  vim.bo[self.buf].modifiable = false
  if moved then output_syntax(self.buf, frame.spans) end
  self.frame = frame -- the fold expression reads the new spans
  for win, saved in pairs(views) do
    api.nvim_win_call(win, function()
      vim.wo[win][0].foldmethod = "expr" -- recompute; closed folds stay closed
      vim.fn.winrestview(saved)
    end)
  end
end

--- The frame shows a failed execution even when the cell is also stale.
---@param id string
---@return string
function Notebook:edge(id)
  local selected = id == self.selected
  if self.frame.cells[id].accent == "error" then return selected and "MarimoCellBorderErrorSelected" or "MarimoCellBorderError" end
  if self.stale[id] then return selected and "MarimoCellBorderStaleSelected" or "MarimoCellBorderStale" end
  return selected and "MarimoCellBorderSelected" or "MarimoCellBorder"
end

--- Work out which cells' frames say they need a run now, and come back for the rest.
---@param frame marimo.Frame
function Notebook:settle(frame)
  local now, since, wake = vim.uv.now(), {}, nil
  self.stale = {}
  for id, cell in pairs(frame.cells) do
    if cell.accent == "stale" then
      since[id] = cell.settling and (self.stale_since[id] or now) or 0
      local remaining = M.stale_delay_ms - (now - since[id])
      if remaining > 0 then
        wake = math.min(wake or remaining, remaining)
      else
        self.stale[id] = true
      end
    end
  end
  self.stale_since = since
  if wake and not self.stale_timer then
    self.stale_timer = vim.defer_fn(function()
      self.stale_timer = nil
      self.program:render()
    end, wake)
  end
end

local function duration(seconds)
  local ms = math.floor(seconds * 1000 + 0.5)
  if ms < 1000 then return ("%dms"):format(ms) end
  if ms < 60000 then return ("%.1fs"):format(ms / 1000) end
  return ("%dm%02ds"):format(math.floor(ms / 60000), math.floor(ms / 1000) % 60)
end

--- The chunks for a cell's top edge, with its labels at the right.
--- Labels that do not fit are dropped from the left.
---@param span marimo.Span
---@param width integer
---@param hl string
---@return marimo.Chunk[] chunks
---@return integer? label_start The window column where the Run label starts.
function Notebook:top_edge(span, width, hl)
  local frame = self.frame --[[@as marimo.Frame]]
  local cell = frame.cells[span.id]
  local run = span.id == self.selected and frame.can_run
  local labels = {} ---@type marimo.Chunk[]
  if cell.name and cell.name ~= "" and cell.name ~= "_" and cell.name ~= "__" then
    labels[#labels + 1] = { cell.name, "MarimoCellName" }
  end
  if cell.changed then labels[#labels + 1] = { "changed", "MarimoChanged" } end
  local count = #cell.diagnostics
  for _, items in pairs(cell.served) do count = count + #items end
  if count > 1 and vim.diagnostic.is_enabled({ bufnr = self.buf }) then
    labels[#labels + 1] = { ("%d diagnostics"):format(count), "Comment" }
  end
  if cell.elapsed then labels[#labels + 1] = { duration(cell.elapsed), "Comment" } end
  if cell.running_since then
    local sec, usec = vim.uv.gettimeofday()
    local elapsed = math.max(0, sec + usec / 1e6 - cell.running_since)
    labels[#labels + 1] = { "running " .. duration(elapsed), "DiagnosticInfo" }
  end
  if run then labels[#labels + 1] = { M.run_label, "MarimoRun" } end
  local strokes
  while #labels > 0 do
    strokes = width - 5 - 2 * (#labels - 1) -- the corners, the gap before the labels, and the final stroke
    for _, label in ipairs(labels) do strokes = strokes - vim.fn.strdisplaywidth(label[1]) end
    if strokes >= 1 then break end
    table.remove(labels, 1)
  end
  if #labels == 0 then return { { ("─"):rep(width - 1) .. "╮", hl } } end
  local chunks = { { ("─"):rep(strokes + 1) .. " ", hl } }
  for index, label in ipairs(labels) do
    if index > 1 then chunks[#chunks + 1] = { "  ", hl } end
    chunks[#chunks + 1] = label
  end
  chunks[#chunks + 1] = { " ─╮", hl }
  return chunks, run and width - 2 - vim.fn.strdisplaywidth(M.run_label) or nil
end

--- Whether a mouse position is on the focused cell's Run label.
---@param mouse table From `getmousepos()`.
---@return boolean
function Notebook:run_hit(mouse)
  local frame = self.frame
  local span = frame and frame.by_id[self.selected or ""]
  if not span or mouse.line ~= span.header or mouse.winid == 0 or api.nvim_win_get_buf(mouse.winid) ~= self.buf then
    return false
  end
  local info = vim.fn.getwininfo(mouse.winid)[1]
  local width = info.width - info.textoff
  if width < 4 then return false end
  local _, start = self:top_edge(span, width, "MarimoCellBorderSelected")
  local col = mouse.wincol - info.textoff
  return start ~= nil and col >= start - 1 and col <= width - 2
end

-- Finish the frame started by the status column at each window's own width.
api.nvim_set_decoration_provider(edges, {
  on_win = function(_, win, buf, top, bottom)
    local self = by_buf[buf]
    local frame = self and self.frame
    if not frame then return false end
    images.schedule(self)
    local info = vim.fn.getwininfo(win)[1]
    local width = info.width - info.textoff
    if width < 4 then return false end
    local function mark(row, opts)
      opts.ephemeral = true
      api.nvim_buf_set_extmark(buf, edges, row - 1, 0, opts)
    end
    for _, span in ipairs(frame.spans) do
      if span.header > bottom + 1 then break end
      if span.bottom > top then
        local hl = self:edge(span.id)
        if span.header > top then
          mark(span.header, { virt_text = (self:top_edge(span, width, hl)), virt_text_win_col = 0 })
          -- Repaint visible clocks without rebuilding the notebook or its outputs.
          if frame.cells[span.id].running_since and not self.tick_pending then
            self.tick_pending = true
            vim.defer_fn(function()
              self.tick_pending = nil
              if not self.program.stopped then api.nvim__redraw({ buf = buf, valid = false, flush = true }) end
            end, 100)
          end
        end
        for row = math.max(span.first, top + 1), math.min(span.bottom - 1, bottom + 1) do
          -- Diagnostic virtual text uses Neovim's default extmark priority (0x1000).
          mark(row, { virt_text = { { "│", hl } }, virt_text_win_col = width - 1, priority = 0x1001 })
        end
        if span.bottom <= bottom + 1 then
          mark(span.bottom, { virt_text = { { ("─"):rep(width - 1) .. "╯", hl } }, virt_text_win_col = 0 })
        end
      end
    end
    return false
  end,
})

--- Place each cell's sign and highlight its output.
---@param frame marimo.Frame
function Notebook:decorate(frame)
  api.nvim_buf_clear_namespace(self.buf, marks, 0, -1)
  for _, span in ipairs(frame.spans) do
    local cell = frame.cells[span.id]
    if cell.sign and (cell.waiting or self.stale[span.id] or not cell.settling) then
      -- Leave the sign column on every source line available for diagnostics.
      api.nvim_buf_set_extmark(self.buf, marks, span.header - 1, 0, { sign_text = cell.sign[1], sign_hl_group = cell.sign[2], priority = 15 })
    end
    for i, chunks in ipairs(span.output.rows) do
      local col = 0
      for _, chunk in ipairs(chunks) do
        local stop = col + #chunk[1]
        if stop > col then
          api.nvim_buf_set_extmark(self.buf, marks, span.bottom + i - 1, col, { end_col = stop, hl_group = chunk[2] })
        end
        col = stop
      end
    end
  end
end

--- Put a window's cursor on a cell's top edge.
---@param id string
---@param win integer
function Notebook:select(id, win)
  local span = self.frame and self.frame.by_id[id]
  if span and api.nvim_win_is_valid(win) then api.nvim_win_set_cursor(win, { span.header, 0 }) end
  self:reselect()
end

--- Scroll a window so a cell's frame, its source, and a row of its output
--- are in view, for editing it. A cell taller than the window is put at the
--- window's top. The window's cursor must be on the cell's top edge.
---@param win integer
---@param span marimo.Span
function Notebook:reveal(win, span)
  api.nvim_win_call(win, function()
    if vim.fn.foldclosed(span.header) ~= -1 then return end
    local info = vim.fn.getwininfo(win)[1]
    local screen = vim.fn.screenpos(win, span.header, 1)
    if screen.row == 0 then return vim.cmd("normal! zt") end
    local above = screen.row - info.winrow -- window rows over the cell's top edge
    local missing = above + math.min(info.height, #span.lines + 3) - info.height
    if missing > 0 then vim.cmd("normal! " .. math.min(missing, above) .. "\005") end -- CTRL-E
  end)
end

--- Highlight the cell the user is now on, if that changed.
function Notebook:reselect()
  -- A notebook whose buffer was wiped may be asked late, by a scheduled
  -- call, and Neovim can have given its buffer number to another notebook.
  if self.program.stopped or not api.nvim_buf_is_valid(self.buf) then return end
  local id = self:current()
  if id == self.selected or not self.frame then return end
  local left = self.selected
  self.selected = id
  minimap.draw(self)
  api.nvim__redraw({ buf = self.buf, valid = false })
  -- Leaving a cell another client changed is taken as having seen the change.
  local seen = left and self.frame.cells[left]
  if left and seen and seen.changed then self.program:dispatch(Msg.left_cell(left)) end
end

--- Move the user to a cell: the open editor if there is one, else the cursor.
---@param id string
---@param from? string Only if the user is still on this cell.
function Notebook:focus(id, from)
  if from and self:current() ~= from then return end
  if self.float then
    editor.open(self, id, vim.fn.mode():sub(1, 1) == "i")
  else
    local win = self:window()
    if win then self:select(id, win) end
    self:reselect()
  end
end

--- After a notebook or cell window closes, report when its last view is gone.
--- BufWinLeave also fires on buffer switches such as Ctrl-^. The window is
--- still valid in that case and can return to the live notebook.
function Notebook:left()
  local win = api.nvim_get_current_win()
  vim.schedule(function()
    if api.nvim_win_is_valid(win) then return end
    if self.program.stopped or not api.nvim_buf_is_valid(self.buf) or #vim.fn.win_findbuf(self.buf) > 0 then return end
    if self.away then return end -- a jump took it from its window, and the user is expected back
    for _, cell in pairs(self.editors) do
      if api.nvim_buf_is_valid(cell.buf) and #vim.fn.win_findbuf(cell.buf) > 0 then return end
    end
    self.program:dispatch(Msg.closed_last_window())
  end)
end

--- Apply a cell edit and show the result before the next key acts on it.
---@param msg marimo.Msg
function Notebook:edit_cells(msg)
  local program = self.program
  program:dispatch(msg)
  vim.wait(M.await_ms, function() return not program:restructuring() end, 5)
  program:render()
end

--- Lay out source and rendered output together so either can be searched,
--- scrolled, or copied with ordinary buffer operations.
---@param view marimo.NotebookView
---@param width integer Notebook width in screen columns.
---@param request_redraw fun()
---@return marimo.Frame
local function frame_for(view, width, request_redraw)
  local lines, spans, by_id, framed_rows = {}, {}, {}, {}
  local longest_cell = 0
  for _, id in ipairs(view.order) do
    local cell = view.cells[id]
    local span = {
      id = id,
      lines = cell.lines,
      header = #lines + 1,
      first = #lines + 2,
      output = output.layout(cell, width, request_redraw),
    }
    lines[#lines + 1] = ""
    vim.list_extend(lines, cell.lines)
    span.bottom = #lines + 1
    lines[#lines + 1] = ""
    for row = span.header, span.bottom do framed_rows[row] = span end
    longest_cell = math.max(longest_cell, #cell.lines)
    for _, chunks in ipairs(span.output.rows) do
      lines[#lines + 1] = table.concat(vim.tbl_map(function(chunk) return chunk[1] end, chunks))
    end
    lines[#lines + 1] = ""
    span.last = #lines
    spans[#spans + 1], by_id[id] = span, span
  end
  lines[#lines + 1] = "" -- a cursor stop below the last cell
  return vim.tbl_extend("force", view, {
    lines = lines,
    spans = spans,
    by_id = by_id,
    framed_rows = framed_rows,
    line_number_digits = #tostring(longest_cell),
  })
end

--- Make the buffer, its marks, and the cell editor match a frame.
---@param view marimo.NotebookView
function Notebook:draw(view)
  -- Drawing into an unloaded buffer would load it again as a plain one.
  if not api.nvim_buf_is_loaded(self.buf) then return end
  local frame = frame_for(view, self:width(), self.request_redraw)
  self:layout(frame)
  self.frame = frame
  self.selected = self:current()
  self:settle(frame)
  self:decorate(frame)
  minimap.draw(self)
  editor.draw(self, frame)
  diagnostics.draw(self, frame)
  lsp.draw(self, frame)
  api.nvim__redraw({ buf = self.buf, valid = false })
  vim.bo[self.buf].modified = frame.modified
  self:report(frame.status, frame.kernel_status)
end

--- Say what the notebook is doing where a statusline can read it: on the
--- notebook's buffer and on each of its cells'.
---@param status string?
---@param kernel_status? string Short label for the notebook's statusline.
function Notebook:report(status, kernel_status)
  local changed = false
  local bufs = { self.buf }
  for _, cell in pairs(self.editors) do
    bufs[#bufs + 1] = cell.buf
  end
  for _, buf in ipairs(bufs) do
    if api.nvim_buf_is_valid(buf) and (vim.b[buf].marimo_status ~= status or vim.b[buf].marimo_kernel_status ~= kernel_status) then
      vim.b[buf].marimo_status = status
      vim.b[buf].marimo_kernel_status = kernel_status
      changed = true
    end
  end
  if changed then vim.cmd.redrawstatus({ bang = true }) end
end

--- Bring every cell buffer in line with its draft.
---@param drafts table<string, marimo.Draft>
function Notebook:sync_editors(drafts) editor.sync(self, drafts) end

--- Fill the location list with cells and open it.
---@param title string
---@param items { id: string, text: string }[]
function Notebook:list(title, items)
  local entries = {}
  for _, item in ipairs(items) do
    local span = self.frame and self.frame.by_id[item.id]
    if span then entries[#entries + 1] = { bufnr = self.buf, lnum = span.header, col = 1, text = item.text } end
  end
  editor.close(self)
  local win = self:window()
  if not win then return end
  vim.fn.setloclist(win, {}, " ", { title = title, items = entries })
  api.nvim_win_call(win, function() vim.cmd.lopen() end)
end

--- Delete the notebook buffer, which detaches the notebook.
function Notebook:close()
  if not api.nvim_buf_is_valid(self.buf) then return end
  vim.bo[self.buf].modified = false
  api.nvim_buf_delete(self.buf, { force = false })
end

--- Send edits, save, and wait until the host has answered. `:write` must
--- finish before it returns, so this is the one place the loop is awaited.
---@param keep? string With `:write!`: the cell whose draft wins over the host's change; "" for every cell.
function Notebook:save(keep)
  local program = self.program
  if keep then program:dispatch(Msg.invoked_keep(keep)) end
  program:dispatch(Msg.invoked_save())
  local settled = vim.wait(30000, function() return not program:saving() end, 10)
  if not settled then error("marimo: timed out waiting for the host to save", 0) end
  program:render()
end

---@param program marimo.Program
---@return marimo.ui.Notebook
function M.create(program)
  local book = program.model.book
  local name = uri.notebook(book.host.key, book.id)
  -- Wiping the only buffer leaves it in place, emptied but still named. Take
  -- such a leftover over rather than fail on its name.
  local buf = uri.buffer(name .. "/notebook") or api.nvim_create_buf(true, true)
  local self = setmetatable({
    program = program,
    request_redraw = function() program:schedule_render() end,
    buf = buf,
    uri = name,
    diagnosed = {},
    editors = {},
    stale = {},
    stale_since = {},
  }, Notebook)
  by_buf[buf] = self
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, {})
  vim.bo[buf].modifiable = false
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "hide"
  api.nvim_buf_set_name(buf, self.uri .. "/notebook")
  statusline.attach(buf, book.path)
  local group = api.nvim_create_augroup("marimo-notebook-" .. buf, { clear = true })
  keymaps.notebook(self, group) -- FileType handlers can now replace or remove defaults.
  vim.bo[buf].filetype = "marimo-notebook"
  vim.bo[buf].syntax = "python"
  api.nvim_set_current_buf(buf)
  self:fold(api.nvim_get_current_win())
  images.detect(self.request_redraw)

  local function on(event, callback) api.nvim_create_autocmd(event, { group = group, buffer = buf, callback = callback }) end
  on("Syntax", function() if self.frame then output_syntax(buf, self.frame.spans) end end)
  on("BufWriteCmd", function() self:save(vim.v.cmdbang == 1 and "" or nil) end)
  -- `:edit!` empties the buffer and reads it again: redraw it instead.
  on("BufReadCmd", function() program:schedule_render() end)
  on("BufUnload", function()
    -- `:bdelete` and `:bunload` leave the buffer in place but empty, with
    -- the session still attached. Detach as `:bwipeout` does. `:edit!`
    -- unloads too, but the buffer is loaded again by the time this runs.
    vim.schedule(function() if not api.nvim_buf_is_loaded(buf) then self:close() end end)
  end)
  on("BufWinEnter", function() self:fold(api.nvim_get_current_win()) end)
  on("WinEnter", function() -- the user is at the notebook, in whichever window of it
    if self.float and api.nvim_get_current_win() ~= self.float.win then editor.close(self) end
    jumps.entered_notebook(self)
  end)
  on("CursorMoved", function() self:reselect() end)
  on("ModeChanged", function(event)
    if event.match ~= "V:n" then return end
    local row = vim.fn.line(".")
    local span = self:at(row)
    -- A forward selection ends on the bottom edge (the gap when folded).
    if span and (row == span.bottom or row == span.last) then
      api.nvim_win_set_cursor(0, { span.header, 0 })
    end
  end)
  on("WinScrolled", function()
    editor.position(self)
    self:reselect()
  end)
  api.nvim_create_autocmd("OptionSet", { group = group, pattern = "laststatus", callback = function()
    if self.float then statusline.show(self.float.win) end
  end })
  api.nvim_create_autocmd({ "WinResized", "VimResized", "TabEnter" }, { group = group, callback = function() program:schedule_render() end })
  on("BufWinLeave", function() self:left() end)
  on("BufLeave", function() jumps.left_notebook(self) end)
  on("BufWinEnter", function() jumps.returned(self) end)
  api.nvim_create_autocmd("BufWinEnter", { group = group, callback = function(args) jumps.entered(self, args.buf) end })
  api.nvim_create_autocmd("BufReadCmd", { group = group, pattern = "marimo://*/cell/*", callback = function(args) jumps.adopt(self, args.buf) end })
  on("BufWipeout", function()
    -- First, and whatever else fails: Neovim refuses some of the tidying
    -- below while it is wiping a buffer, and the session must not outlive
    -- its notebook.
    program:stop()
    pcall(self.report, self, nil)
    if self.pause and not self.pause:is_closing() then self.pause:close() end
    pcall(images.clear, self)
    pcall(lsp.close, self)
    pcall(editor.close, self)
    for _, cell in pairs(self.editors) do
      if api.nvim_buf_is_valid(cell.buf) and not vim.bo[cell.buf].modified then
        pcall(api.nvim_buf_delete, cell.buf, { force = true })
      end
    end
    pcall(api.nvim_del_augroup_by_id, group)
  end)
  return self
end

return M
