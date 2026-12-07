-- Lay out a cell's outputs for the notebook window. Kitty placements use
-- offsets into the same buffer lines that Neovim displays.
local images = require("marimo.ui.images")
local markdown = require("marimo.lib.markdown")
local media = require("marimo.lib.media")
local traceback = require("marimo.lib.traceback")

local M = {}

---@class marimo.ui.OutputLayout
---@field rows marimo.Chunk[][] Buffer rows, including the blank rows reserved for images.
---@field pictures marimo.Picture[] Images in display order, each with a zero-based offset into `rows`.

---@param layout marimo.ui.OutputLayout
---@param item marimo.protocol.Media
---@param width integer
---@param request_redraw fun()
local function append_media(layout, item, width, request_redraw)
  local rows, pictures = layout.rows, layout.pictures
  local text, markdown_source
  for _, representation in ipairs(media.representations(item)) do
    if not images.supports_format(representation.mimetype) then
      text, markdown_source = media.text(representation)
      break
    end
    local picture, pending = images.picture(representation, width - 2, #rows, request_redraw)
    if picture then
      pictures[#pictures + 1] = picture
      for _ = 1, picture.rows do rows[#rows + 1] = { { "", "Normal" } } end
      return
    end
    if pending then break end
  end
  if not text then
    rows[#rows + 1] = { { "  ‹image›  :MarimoOpen", "Comment" } }
  elseif markdown_source then
    for _, chunks in ipairs(markdown.rows(markdown_source, width)) do
      rows[#rows + 1] = vim.list_extend({ { "  ", "Normal" } }, chunks)
    end
  elseif text ~= "" then
    for line in vim.gsplit(text:gsub("\n$", ""), "\n", { plain = true }) do
      rows[#rows + 1] = { { "  ", "Normal" }, { line, "Normal" } }
    end
  end
end

--- Lay out a cell's outputs in display order. For each MIME bundle, use the
--- first representation the notebook can display.
---@param cell marimo.CellView
---@param width integer Available screen columns.
---@param request_redraw fun() Schedule a fresh layout after an image conversion finishes.
---@return marimo.ui.OutputLayout
function M.layout(cell, width, request_redraw)
  local layout = { rows = {}, pictures = {} }
  local rows = layout.rows
  for _, item in ipairs(cell.outputs) do
    if item.kind == "error" then
      for _, chunks in ipairs(traceback.rows(item)) do
        rows[#rows + 1] = vim.list_extend({ { "  ", "Normal" } }, chunks)
      end
    else
      append_media(layout, item.media, width, request_redraw)
    end
  end
  if cell.input then
    local prompt = cell.input.prompt ~= "" and cell.input.prompt or "input"
    rows[#rows + 1] = { { "  ⌨ " .. prompt:gsub("[\r\n]+", " ") .. "  :MarimoInput", "DiagnosticInfo" } }
  end
  return layout
end

return M
