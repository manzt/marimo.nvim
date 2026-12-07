-- A hover or a diagnostic popup, opened from a cell.
--
-- Neovim fits such a popup inside the window the cursor is in: as many
-- lines as that window has above or below the cursor, less the border. A
-- cell's window is as tall as its source, so in a cell of one line that is
-- no lines at all, and Neovim fails to open the popup ("Invalid 'height'").
-- A popup is not held inside its window, so from a cell it is fitted to the
-- screen.
--
-- Neovim offers no setting for this, so its function is wrapped. The wrap
-- changes nothing unless the cursor is in a cell's buffer and the popup is
-- placed by the cursor; every other caller gets what Neovim computed.

local api = vim.api

local M = {}

local installed = false

function M.install()
  if installed then return end
  installed = true
  -- TODO: Drop this wrapper once the oldest supported Neovim can show a
  -- bordered, multiline popup at the cursor in a one-line cell.
  local make = vim.lsp.util.make_floating_popup_options
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.lsp.util.make_floating_popup_options = function(width, height, opts)
    local made = make(width, height, opts)
    opts = opts or {}
    if (opts.relative or "cursor") ~= "cursor" or not api.nvim_buf_get_name(0):find("^marimo://.-/cell/") then return made end
    local border = opts.border or vim.o.winborder
    local edges = (border == nil or border == "" or border == "none") and 0 or 2
    local row = vim.fn.screenpos(0, vim.fn.line("."), vim.fn.col(".")).row
    local above, below = row - 1, vim.o.lines - vim.o.cmdheight - row
    local under = below > above
    if opts.anchor_bias == "below" then
      under = below > above or height <= below
    elseif opts.anchor_bias == "above" then
      under = not (above > below or height <= above)
    end
    made.height = math.max(1, math.min((under and below or above) - edges, height))
    made.anchor = (under and "N" or "S") .. made.anchor:sub(2)
    made.row = (under and 1 or 0) + (opts.offset_y or 0)
    return made
  end
end

return M
