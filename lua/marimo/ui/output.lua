-- Lay out a cell's outputs for the notebook window. Kitty placements use
-- offsets into the same virtual lines that Neovim displays.
local images = require("marimo.ui.images")
local markdown = require("marimo.lib.markdown")
local media = require("marimo.lib.media")

local M = {}

---@class marimo.ui.OutputLayout
---@field rows marimo.Chunk[][]
---@field pictures marimo.Picture[]

---@param cell marimo.CellView
---@param width integer Available screen columns.
---@return marimo.ui.OutputLayout
function M.layout(cell, width)
  local rows, pictures = {}, {}
  for _, item in ipairs(cell.outputs) do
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
    else
      local start = #rows
      for line in vim.gsplit(vim.trim(part.text), "\n", { trimempty = true }) do
        if #rows - start == 7 then
          rows[#rows + 1] = { { "  …  :MarimoOutput", "Comment" } }
          break
        end
        rows[#rows + 1] = { { "  ", "Normal" }, { vim.fn.strcharpart(line, 0, 200), "Normal" } }
      end
    end
  end
  if #rows == 0 then rows[1] = { { "  <empty>", "Comment" } } end
  if cell.input then
    local prompt = cell.input.prompt ~= "" and cell.input.prompt or "input"
    rows[#rows + 1] = { { "  ⌨ " .. prompt .. "  :MarimoInput", "DiagnosticInfo" } }
  end
  return { rows = rows, pictures = pictures }
end

return M
