-- Lay out a cell's outputs for the notebook window. Kitty placements use
-- offsets into the same buffer lines that Neovim displays.
local images = require("marimo.ui.images")
local markdown = require("marimo.lib.markdown")
local media = require("marimo.lib.media")
local traceback = require("marimo.lib.traceback")

local M = {}

---@class marimo.ui.OutputLayout
---@field rows marimo.Chunk[][]
---@field pictures marimo.Picture[]

---@param layout marimo.ui.OutputLayout
local function append_media(layout, item, width, redraw)
  local rows, pictures = layout.rows, layout.pictures
  local text, prose
  for _, rep in ipairs(media.representations(item)) do
    if not images.formats[rep.mimetype] then
      text, prose = media.text(rep)
      break
    end
    local picture, pending = images.picture(rep, width - 2, #rows, redraw)
    if picture then
      pictures[#pictures + 1] = picture
      for _ = 1, picture.rows do rows[#rows + 1] = { { "", "Normal" } } end
      return
    end
    if pending then break end
  end
  if not text then
    rows[#rows + 1] = { { "  ‹image›  :MarimoOpen", "Comment" } }
  elseif prose then
    for _, chunks in ipairs(markdown.rows(prose, width)) do
      rows[#rows + 1] = vim.list_extend({ { "  ", "Normal" } }, chunks)
    end
  elseif text ~= "" then
    for line in vim.gsplit(text:gsub("\n$", ""), "\n", { plain = true }) do
      rows[#rows + 1] = { { "  ", "Normal" }, { line, "Normal" } }
    end
  end
end

---@param cell marimo.CellView
---@param width integer Available screen columns.
---@param redraw fun()
---@return marimo.ui.OutputLayout
function M.layout(cell, width, redraw)
  local layout = { rows = {}, pictures = {} }
  local rows = layout.rows
  for _, item in ipairs(cell.outputs) do
    if item.kind == "error" then
      for _, chunks in ipairs(traceback.rows(item)) do
        rows[#rows + 1] = vim.list_extend({ { "  ", "Normal" } }, chunks)
      end
    else
      append_media(layout, item.media, width, redraw)
    end
  end
  if cell.input then
    local prompt = cell.input.prompt ~= "" and cell.input.prompt or "input"
    rows[#rows + 1] = { { "  ⌨ " .. prompt:gsub("[\r\n]+", " ") .. "  :MarimoInput", "DiagnosticInfo" } }
  end
  return layout
end

return M
