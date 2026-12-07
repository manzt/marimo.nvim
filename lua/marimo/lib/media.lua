-- Read the formats in a cell output and prepare text for display.

local html = require("marimo.lib.html")

local M = {}

local preferred_types = { "text/markdown", "image/png", "image/jpeg", "image/webp", "text/plain", "text/html" }

---@type table<marimo.protocol.Media, marimo.protocol.Media[]>
local bundle_cache = setmetatable({}, { __mode = "k" })

--- Return the formats to try for one output. A bundle prefers Markdown, PNG,
--- JPEG, WebP, plain text, then HTML. If the output uses a single format or
--- the bundle has no recognized entries, return the original record in a list.
--- Bundle entries retain their identity so redraws can reuse converted images.
---@param media marimo.protocol.Media
---@return marimo.protocol.Media[]
function M.representations(media)
  if media.mimetype ~= "application/vnd.marimo+mimebundle" then return { media } end
  local parts = bundle_cache[media]
  if not parts then
    parts = {}
    local ok, bundle = pcall(vim.json.decode, media.data)
    if ok and type(bundle) == "table" then
      for _, mime_type in ipairs(preferred_types) do
        local data = bundle[mime_type]
        if type(data) == "string" then parts[#parts + 1] = { mimetype = mime_type, data = data } end
      end
    end
    bundle_cache[media] = parts
  end
  return #parts > 0 and parts or { media }
end

local text_cache = setmetatable({}, { __mode = "k" })

--- Read one representation as text.
---@param media marimo.protocol.Media
---@return string text Plain text for display, or a label for an unsupported format.
---@return string? markdown Source for the Markdown renderer, when available.
function M.text(media)
  local mime_type, data = media.mimetype, media.data
  if mime_type == "text/html" or mime_type == "text/markdown" then
    if not text_cache[media] then text_cache[media] = html.project(mime_type, data) end
    return text_cache[media].text, text_cache[media].markdown
  end
  if mime_type:find("vega", 1, true) then return "‹Vega-Lite chart›" end
  if vim.startswith(mime_type, "text/") or mime_type == "application/json" then return data end
  return "‹" .. mime_type .. "›"
end

return M
