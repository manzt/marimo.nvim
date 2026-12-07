-- Choose a display representation for host media.

local html = require("marimo.lib.html")

local M = {}

--- Representations to try, best first, when a bundle offers several.
local preferred = { "text/markdown", "image/png", "image/jpeg", "image/webp", "text/plain", "text/html" }
local bundles = setmetatable({}, { __mode = "k" })

--- Keep the same representation records across redraws, including conversions in flight.
---@param media marimo.protocol.Media
---@return marimo.protocol.Media[]
function M.representations(media)
  if media.mimetype ~= "application/vnd.marimo+mimebundle" then return { media } end
  local parts = bundles[media]
  if not parts then
    parts = {}
    local ok, bundle = pcall(vim.json.decode, media.data)
    if ok and type(bundle) == "table" then
      for _, mime in ipairs(preferred) do
        if type(bundle[mime]) == "string" then parts[#parts + 1] = { mimetype = mime, data = bundle[mime] } end
      end
    end
    bundles[media] = parts
  end
  return #parts > 0 and parts or { media }
end

local prose = setmetatable({}, { __mode = "k" })

---@param media marimo.protocol.Media
---@return string text, string? markdown
function M.text(media)
  local mime, data = media.mimetype, media.data
  if mime == "text/html" or mime == "text/markdown" then
    if not prose[media] then prose[media] = html.project(mime, data) end
    return prose[media].text, prose[media].markdown
  end
  if mime:find("vega", 1, true) then return "‹Vega-Lite chart›" end
  if vim.startswith(mime, "text/") or mime == "application/json" then return data end
  return "‹" .. mime .. "›"
end

return M
