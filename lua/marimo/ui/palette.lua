-- Geometry and typography shared by the notebook and environment palettes.
local api = vim.api
local M = { size = { width = 0.8, height = 0.8, max_width = 100 }, blend = 60 }

function M.highlights()
  local links = {
    MarimoPickerTitle = "IncSearch",
    MarimoPickerTitleHelp = "Search",
    MarimoPickerHeading = "Title",
    MarimoPickerReady = "DiagnosticOk",
    MarimoPickerDim = "Comment",
    MarimoPickerKey = "Special",
    MarimoPickerAsk = "WarningMsg",
  }
  for name, link in pairs(links) do
    api.nvim_set_hl(0, name, { link = link, default = true })
  end
  api.nvim_set_hl(0, "MarimoPickerBold", { bold = true, default = true })
  api.nvim_set_hl(0, "MarimoPickerBackdrop", { bg = "#000000", default = true })
end

local function geometry(size)
  local lines, columns = vim.o.lines - vim.o.cmdheight, vim.o.columns
  local width = math.max(1, math.min(columns - 2, size.max_width, math.floor(columns * size.width)))
  local height = math.max(1, math.min(lines - 2, math.floor(lines * size.height)))
  return {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((lines - height - 2) / 2)),
    col = math.max(0, math.floor((columns - width - 2) / 2)),
  }
end

local function backdrop(blend, zindex)
  if blend < 100 and vim.o.termguicolors then
    local behind = api.nvim_create_buf(false, true)
    vim.bo[behind].bufhidden = "wipe"
    local win = api.nvim_open_win(behind, false, {
      relative = "editor",
      width = vim.o.columns,
      height = vim.o.lines,
      row = 0,
      col = 0,
      style = "minimal",
      focusable = false,
      border = "none",
      zindex = zindex,
    })
    vim.wo[win].winhighlight = "Normal:MarimoPickerBackdrop"
    vim.wo[win].winblend = blend
    return win
  end
end

function M.open(buf, opts)
  opts = opts or {}
  M.highlights()
  local size = opts.size or M.size
  local config = geometry(size)
  -- Leave room above the palette for Fidget's progress window (45 by default).
  config.zindex = math.max(40, (api.nvim_win_get_config(0).zindex or 0) + 2)
  config.style = "minimal"
  if vim.tbl_contains({ "", "none", "shadow", "solid" }, vim.o.winborder) then config.border = "rounded" end
  local behind = backdrop(opts.blend or M.blend, config.zindex - 1)
  local win = api.nvim_open_win(buf, true, config)
  vim.wo[win].wrap, vim.wo[win].cursorline = opts.wrap or false, not opts.wrap
  local resize = api.nvim_create_autocmd("VimResized", { callback = function()
    api.nvim_win_set_config(win, geometry(size))
    if behind and api.nvim_win_is_valid(behind) then
      api.nvim_win_set_config(behind, { relative = "editor", row = 0, col = 0, width = vim.o.columns, height = vim.o.lines })
    end
    if opts.resize then opts.resize() end
  end })
  api.nvim_create_autocmd("WinClosed", { pattern = tostring(win), once = true, callback = function()
    api.nvim_del_autocmd(resize)
    if behind and api.nvim_win_is_valid(behind) then api.nvim_win_close(behind, true) end
  end })
  return win
end

function M.heading(width, label, back, close_only)
  local title = " " .. label .. " "
  local hint = close_only and "  press q to close" or "  press ? for " .. (back or "help")
  return math.max(0, math.floor((width - #title - #hint) / 2)), {
    { title, back and "MarimoPickerTitleHelp" or "MarimoPickerTitle" }, { hint, "MarimoPickerDim" },
  }
end

---@alias marimo.ui.PaletteChunk { [1]: string, [2]: string? } Text and an optional highlight group.
---@alias marimo.ui.AddPaletteLine fun(indent: integer, chunks: marimo.ui.PaletteChunk[]): integer

--- Append a section of shortcuts with the keys aligned after their descriptions.
---@param add_line marimo.ui.AddPaletteLine
---@param entries { key: string, desc: string }[]
---@param section? string
function M.shortcuts(add_line, entries, section)
  local width = 0
  for _, entry in ipairs(entries) do width = math.max(width, #entry.desc) end
  add_line(2, { { section or "Keyboard shortcuts", "MarimoPickerBold" } })
  for _, entry in ipairs(entries) do
    add_line(2, { { entry.desc .. (" "):rep(width - #entry.desc + 3), "MarimoPickerDim" }, { entry.key, "MarimoPickerKey" } })
  end
end

local ns = api.nvim_create_namespace("marimo.palette")

--- Build one frame of a palette. Each call to `add_line` returns its one-based
--- row so the picker can associate that row with a notebook or host.
---@param buf integer Destination buffer.
---@return marimo.ui.AddPaletteLine add_line
---@return fun() finish Replace the buffer contents and highlights, then leave it read-only.
function M.writer(buf)
  local lines, spans = {}, {}
  local function add_line(indent, pieces)
    local line = (" "):rep(indent)
    for _, piece in ipairs(pieces) do
      if piece[2] and #piece[1] > 0 then spans[#spans + 1] = { #lines, #line, #line + #piece[1], piece[2] } end
      line = line .. piece[1]
    end
    lines[#lines + 1] = line
    return #lines
  end
  local function finish()
    vim.bo[buf].modifiable = true
    api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for i, span in ipairs(spans) do
      api.nvim_buf_set_extmark(buf, ns, span[1], span[2], { end_col = span[3], hl_group = span[4], priority = 100 + i })
    end
  end
  return add_line, finish
end

--- Open a read-only palette. The body is drawn again when the editor resizes.
---@param title string
---@param body fun(add_line: marimo.ui.AddPaletteLine)
function M.show(title, body)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local win
  local function draw()
    local add_line, finish = M.writer(buf)
    add_line(0, {})
    add_line(M.heading(api.nvim_win_get_width(win), title, nil, true))
    add_line(0, {})
    body(add_line)
    finish()
  end
  win = M.open(buf, { wrap = true, resize = draw })
  draw()
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, function() api.nvim_win_close(win, true) end, { buffer = buf, nowait = true })
  end
end

return M
