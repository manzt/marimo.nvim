-- Read the host's traceback as lines of highlighted text. marimo's HTML is
-- rendered by Pygments' PythonTracebackLexer. Its spans carry the token roles.
local html = require("marimo.lib.html")
local M = {}

local groups = {
  gt = "Comment", gr = "DiagnosticError", pm = "DiagnosticError",
  nb = "Special", nf = "Function", m = "Number", mi = "Number", mf = "Float",
  k = "Keyword", kn = "Keyword", kc = "Constant", o = "Operator", ow = "Keyword",
  s = "String", s1 = "String", s2 = "String", c = "Comment", c1 = "Comment",
}

local cache = setmetatable({}, { __mode = "k" })

---@param item marimo.OutputPart
---@return marimo.Chunk[][]
function M.rows(item)
  local media = item.media
  if media.mimetype ~= "text/html" and media.mimetype ~= "application/vnd.marimo+traceback" then
    local lines = vim.split(media.data:gsub("\r\n", "\n"):gsub("\n$", ""), "\n", { plain = true })
    local rows = {}
    for _, line in ipairs(lines) do
      local name = item.name
      if name and (line == name or vim.startswith(line, name .. ":")) then
        rows[#rows + 1] = { { name, "DiagnosticError" }, { line:sub(#name + 1), "Normal" } }
      else
        rows[#rows + 1] = { { line, #lines == 1 and "DiagnosticError" or "Normal" } }
      end
    end
    return rows
  end

  if cache[media] then return cache[media] end
  local rows = { {} }
  local function visit(node, group)
    if type(node) == "string" then
      for i, piece in ipairs(vim.split(node, "\n", { plain = true })) do
        if i > 1 then rows[#rows + 1] = {} end
        local row = rows[#rows]
        if piece ~= "" then row[#row + 1] = { piece, group } end
      end
    elseif node.tag == "br" then
      rows[#rows + 1] = {}
    elseif node.tag ~= "style" and node.tag ~= "script" and node.tag ~= "template" then
      for class in (node.attrs.class or ""):gmatch("%S+") do group = groups[class] or group end
      for _, child in ipairs(node.children) do visit(child, group) end
      if (node.tag == "pre" or node.tag == "p" or node.tag == "div") and #rows[#rows] > 0 then rows[#rows + 1] = {} end
    end
  end
  visit(html.parse(media.data), "Normal")
  while #rows > 1 and #rows[#rows] == 0 do table.remove(rows) end
  cache[media] = rows
  return rows
end

return M
