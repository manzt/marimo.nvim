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
local function append_media(layout, item, width)
  local rows, pictures = layout.rows, layout.pictures
  local part = media.project(item)
  if part.mimetype == "image/png" then
    local picture = images.enabled() and images.picture(part.data, width - 2, #rows)
    if picture then
      pictures[#pictures + 1] = picture
      for _ = 1, picture.rows do rows[#rows + 1] = { { "", "Normal" } } end
    else
      rows[#rows + 1] = { { "  ‹image›  :MarimoOpen", "Comment" } }
    end
  elseif part.markdown then
    for _, chunks in ipairs(markdown.rows(part.markdown, width)) do
      rows[#rows + 1] = vim.list_extend({ { "  ", "Normal" } }, chunks)
    end
  elseif part.text ~= "" then
    for line in vim.gsplit(part.text:gsub("\n$", ""), "\n", { plain = true }) do
      rows[#rows + 1] = { { "  ", "Normal" }, { line, "Normal" } }
    end
  end
end

---@param cell marimo.CellView
---@param width integer Available screen columns.
---@return marimo.ui.OutputLayout
function M.layout(cell, width)
  local layout = { rows = {}, pictures = {} }
  local rows = layout.rows
  for _, item in ipairs(cell.outputs) do
    if item.kind == "error" then
      for _, chunks in ipairs(traceback.rows(item)) do
        rows[#rows + 1] = vim.list_extend({ { "  ", "Normal" } }, chunks)
      end
    else
      append_media(layout, item.media, width)
    end
  end
  if cell.input then
    local prompt = cell.input.prompt ~= "" and cell.input.prompt or "input"
    rows[#rows + 1] = { { "  ⌨ " .. prompt:gsub("[\r\n]+", " ") .. "  :MarimoInput", "DiagnosticInfo" } }
  end
  return layout
end

return M
