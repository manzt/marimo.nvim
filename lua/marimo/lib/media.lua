-- Choose a display representation for host media. Unknown MIME types keep
-- their payload and use the type name as a text fallback.

local html = require("marimo.lib.html")

local M = {}

---@class marimo.Representation : marimo.protocol.Media The selected MIME representation and its text fallback.
---@field text string
---@field markdown? string Present when the output is prose.

--- Projecting HTML is the costly step, so remember it per media record.
local cache = setmetatable({}, { __mode = "k" })

--- Representations to try, best first, when a bundle offers several.
local preferred = { "text/markdown", "image/png", "text/plain", "text/html" }

--- Select a representation from a MIME bundle and prepare its text fallback.
---@param media marimo.protocol.Media
---@return marimo.Representation
function M.project(media)
  if cache[media] then return cache[media] end
  local mime, data = media.mimetype, media.data
  if mime == "application/vnd.marimo+mimebundle" then
    local ok, bundle = pcall(vim.json.decode, data)
    if ok and type(bundle) == "table" then
      for _, kind in ipairs(preferred) do
        if type(bundle[kind]) == "string" then
          mime, data = kind, bundle[kind]
          break
        end
      end
    end
  end
  local shown = { mimetype = mime, data = data, text = "‹" .. mime .. "›" } ---@type marimo.Representation
  if mime == "text/html" or mime == "text/markdown" then
    local prose = html.project(mime, data)
    shown.text, shown.markdown = prose.text, prose.markdown
  elseif mime:find("vegalite", 1, true) or mime:find("vega", 1, true) then
    shown.text = "‹Vega-Lite chart›"
  elseif mime == "text/plain" then
    shown.text = data
  elseif vim.startswith(mime, "text/") or mime == "application/json" then
    shown.text = data:sub(1, html.limit)
  end
  cache[media] = shown
  return shown
end

--- Format the ordered outputs for :MarimoOutput. A traceback uses plain text.
---@param outputs marimo.protocol.Media[]
---@param traceback? marimo.protocol.Media
---@return string body, boolean markdown
function M.transcript(outputs, traceback)
  local parts = vim.tbl_map(M.project, outputs)
  local markdown = not traceback and vim.iter(parts):any(function(part) return part.markdown ~= nil end)
  local lines = vim.tbl_map(function(part)
    -- Indentation keeps console text and errors literal beside Markdown.
    if markdown then return part.markdown or ("    " .. part.text:gsub("\n", "\n    ")) end
    return part.text
  end, parts)
  local body = table.concat(lines, markdown and "\n\n" or "\n")
  if traceback then body = body .. "\n\n" .. M.project(traceback).text end
  return body:find("%S") and body or "No displayed output", markdown
end

return M
