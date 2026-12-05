-- Turn a cell's result into something a text editor can show.
--
-- Only what the host protocol delivers is rendered. A media type with no
-- text form here is named, not converted by an outside tool.

local html = require("marimo.lib.html")

local M = {}

---@class marimo.Shown
---@field text string
---@field markdown? string Present when the output is prose.
---@field mime? string
---@field png? string Base64 PNG bytes, when the output is an image.

--- Projecting HTML is the costly step, so remember it per media record.
local cache = setmetatable({}, { __mode = "k" })

--- Representations to try, best first, when a bundle offers several.
local preferred = { "text/markdown", "image/png", "text/plain", "text/html" }

---@param media marimo.protocol.Media?
---@return marimo.Shown
function M.project(media)
  if not media then return { text = "" } end
  if cache[media] then return cache[media] end
  local mime, data = media.mimetype, media.data
  local shown ---@type marimo.Shown
  if mime == "text/html" or mime == "text/markdown" then
    shown = html.project(mime, data) --[[@as marimo.Shown]]
  elseif mime == "application/vnd.marimo+mimebundle" then
    local ok, bundle = pcall(vim.json.decode, data)
    shown = { text = "‹" .. mime .. "›" }
    for _, kind in ipairs(preferred) do
      if ok and type(bundle) == "table" and type(bundle[kind]) == "string" then
        shown = M.project({ mimetype = kind, data = bundle[kind] })
        break
      end
    end
  elseif mime == "image/png" then
    shown = { text = "", png = (data:gsub("^data:image/png;base64,", "")) }
  elseif mime:find("vegalite", 1, true) or mime:find("vega", 1, true) then
    shown = { text = "‹Vega-Lite chart›" }
  elseif vim.startswith(mime, "text/") or mime == "application/json" then
    shown = { text = data:sub(1, html.limit) }
  else
    shown = { text = "‹" .. mime .. "›" }
  end
  shown.mime = shown.mime or mime
  cache[media] = shown
  return shown
end

---@class marimo.Picture
---@field png string Base64 PNG bytes.
---@field width integer Width in pixels.
---@field height integer Height in pixels.
---@field rows integer Height in terminal rows.
---@field offset integer Number of output rows before the image.

M.max_image_rows = 14

--- How a PNG should sit under its cell: the rows to give it, and its size
--- in pixels.
---
--- Only the height is chosen here; the terminal scales the width to keep the
--- image's shape, since only it knows how big a cell is in pixels. The height
--- is capped so the scaled width stays within `width` columns, assuming a
--- cell is at least 0.4 times as wide as it is tall.
---@param png string Base64 PNG.
---@param width integer Columns available.
---@param offset integer Number of output rows before the image.
---@return marimo.Picture? picture Nil if the data is not a PNG.
function M.picture(png, width, offset)
  local ok, head = pcall(vim.base64.decode, png:sub(1, 32)) -- the first 24 bytes hold the size
  if not ok or head:sub(2, 4) ~= "PNG" or #head < 24 then return end
  local function int(at)
    local a, b, c, d = head:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  local w, h = int(17), int(21)
  if w == 0 or h == 0 then return end
  local rows = math.max(1, math.min(M.max_image_rows, math.floor(width * 0.4 * h / w)))
  return { png = png, rows = rows, width = w, height = h, offset = offset }
end

--- Project console entries, the final output, and any error in display order.
--- Consecutive plain text shares a block so the notebook can cap its preview.
---@param result marimo.CellResult
---@return marimo.Shown[]
function M.render(result)
  local parts, lines = {}, {}
  local function flush(markdown)
    local body = vim.trim(table.concat(lines, "\n"))
    if body ~= "" or markdown then parts[#parts + 1] = { text = body, markdown = markdown } end
    lines = {}
  end
  local function append(shown)
    if shown.png then
      flush()
      parts[#parts + 1] = shown
    elseif shown.text ~= "" then
      lines[#lines + 1] = shown.text
    end
  end
  for _, entry in ipairs(result.console) do
    local content = entry.content
    if content.kind == "text" then
      lines[#lines + 1] = content.text:gsub("\n$", "")
    else
      append(M.project(content.media))
    end
  end
  local output = M.project(result.media)
  local markdown
  if output.markdown and output.markdown ~= "" then
    -- Indented blocks keep console text and errors literal beside the prose.
    local console = table.concat(lines, "\n")
    local function indent(text) return "    " .. text:gsub("\n", "\n    ") end
    markdown = (console:find("%S") and indent(console) .. "\n\n" or "")
      .. output.markdown .. (result.error and "\n\n" .. indent(result.error) or "")
  end
  append(output)
  if result.error then lines[#lines + 1] = result.error end
  flush(markdown)
  return parts
end

return M
