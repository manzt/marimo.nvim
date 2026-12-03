-- Read HTML output as text or Markdown.
--
-- marimo sends most output as HTML. This parses it tolerantly and projects
-- the standard elements. marimo's own custom elements (tables, widgets) keep
-- their data in attributes the host protocol does not describe, so each
-- appears as a named slot such as ‹Slider›.

local M = {}

---@class marimo.html.Node
---@field tag string Lower-case; empty for the root.
---@field attrs table<string, string>
---@field children (marimo.html.Node|string)[]

local void = {}
for name in ("area base br col embed hr img input link meta param source track wbr"):gmatch("%S+") do
  void[name] = true
end

local named = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " " }

local function utf8(code)
  if code < 0x80 then return string.char(code) end
  if code < 0x800 then return string.char(0xC0 + bit.rshift(code, 6), 0x80 + bit.band(code, 0x3F)) end
  if code < 0x10000 then
    return string.char(0xE0 + bit.rshift(code, 12), 0x80 + bit.band(bit.rshift(code, 6), 0x3F), 0x80 + bit.band(code, 0x3F))
  end
  return string.char(
    0xF0 + bit.rshift(code, 18),
    0x80 + bit.band(bit.rshift(code, 12), 0x3F),
    0x80 + bit.band(bit.rshift(code, 6), 0x3F),
    0x80 + bit.band(code, 0x3F)
  )
end

local function unescape(text)
  return (
    text:gsub("&(#?)(%w+);", function(hash, body)
      if hash == "" then return named[body] end
      local code = body:match("^[xX]") and tonumber(body:sub(2), 16) or tonumber(body)
      return code and code < 0x110000 and utf8(code) or nil
    end)
  )
end

--- The index of the `>` that ends a tag, skipping quoted attribute values.
local function tag_end(raw, from)
  local quote
  for i = from, #raw do
    local char = raw:sub(i, i)
    if quote then
      if char == quote then quote = nil end
    elseif char == '"' or char == "'" then
      quote = char
    elseif char == ">" then
      return i
    end
  end
  return #raw + 1
end

local function attributes(source)
  local attrs, pos = {}, 1
  while true do
    local _, name_end, name = source:find("^%s*([^%s=/]+)", pos)
    if not name then return attrs end
    pos = name_end + 1
    local _, quote_at, quote = source:find("^%s*=%s*([\"'])", pos)
    if quote then
      local close = source:find(quote, quote_at + 1, true) or (#source + 1)
      attrs[name:lower()] = unescape(source:sub(quote_at + 1, close - 1))
      pos = close + 1
    else
      local _, value_end, value = source:find("^%s*=%s*([^%s]+)", pos)
      attrs[name:lower()] = value and unescape(value) or ""
      pos = value and value_end + 1 or pos
    end
  end
end

---@param raw string
---@return marimo.html.Node
function M.parse(raw)
  local root = { tag = "", attrs = {}, children = {} }
  local stack = { root }
  local function add(child)
    local top = stack[#stack]
    top.children[#top.children + 1] = child
  end
  local pos = 1
  while pos <= #raw do
    local open = raw:find("<", pos, true)
    if not open then
      add(unescape(raw:sub(pos)))
      break
    end
    if open > pos then add(unescape(raw:sub(pos, open - 1))) end
    if raw:sub(open, open + 3) == "<!--" then
      local close = raw:find("-->", open + 4, true)
      pos = close and close + 3 or #raw + 1
    elseif raw:find("^</%a", open) then
      local close = raw:find(">", open, true) or #raw
      local name = raw:sub(open + 2, close - 1):match("^[^%s>]+"):lower()
      for depth = #stack, 2, -1 do
        if stack[depth].tag == name then
          for i = #stack, depth, -1 do
            stack[i] = nil
          end
          break
        end
      end
      pos = close + 1
    elseif raw:find("^<%a", open) then
      local close = tag_end(raw, open + 1)
      local inner = raw:sub(open + 1, close - 1)
      local self_closing = inner:sub(-1) == "/"
      local name, rest = (self_closing and inner:sub(1, -2) or inner):match("^([^%s/]+)(.*)$")
      name = name:lower()
      local node = { tag = name, attrs = attributes(rest), children = {} }
      add(node)
      pos = close + 1
      if name == "script" or name == "style" then
        local _, finish = raw:lower():find("</" .. name .. "%s*>", pos)
        pos = finish and finish + 1 or #raw + 1
      elseif not void[name] and not self_closing then
        stack[#stack + 1] = node
      end
    elseif raw:find("^<[!?]", open) then
      local close = raw:find(">", open, true)
      pos = close and close + 1 or #raw + 1
    else
      add("<")
      pos = open + 1
    end
  end
  return root
end

---@param node marimo.html.Node|string
---@return string
local function plain(node)
  if type(node) == "string" then return node end
  if node.tag == "style" or node.tag == "script" then return "" end
  local parts = {}
  for _, child in ipairs(node.children) do
    parts[#parts + 1] = plain(child)
  end
  return table.concat(parts)
end

--- A run of backticks longer than any in `text`, at least `minimum` long.
local function backticks(text, minimum)
  local longest = 0
  for run in text:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  return ("`"):rep(math.max(minimum, longest + 1))
end

--- A marimo custom element, named but not decoded.
local function slot(tag, markdown)
  local name = tag and tag:gsub("^marimo%-", ""):gsub("%-", " ") or "UI element"
  local label = "‹" .. name:sub(1, 1):upper() .. name:sub(2) .. "›"
  return markdown and "`" .. label .. "`" or label
end

local inline_markers = { strong = "**", b = "**", em = "*", i = "*", del = "~~" }
local opaque = { svg = "SVG image", canvas = "Canvas", iframe = "Embedded page", video = "Video", audio = "Audio" }

---@param node marimo.html.Node|string
---@param markdown boolean Emit Markdown instead of plain text.
---@param prose boolean The content is running text, where whitespace collapses.
---@param depth integer
---@return string
local function represent(node, markdown, prose, depth)
  if type(node) == "string" then
    if not node:find("%S") and node:find("\n", 1, true) then return "" end
    if prose then node = node:gsub("[ \t\r\n]+", " ") end
    if markdown then return (node:gsub("([\\`*_%[%]<>|~])", "\\%1")) end
    return node
  end
  local tag, attrs = node.tag, node.attrs
  if tag == "script" or tag == "style" or tag == "template" then return "" end
  if depth >= 96 then return plain(node) end
  local classes = vim.split(attrs.class or "", "%s+", { trimempty = true })

  if tag == "pre" or (tag == "div" and vim.tbl_contains(classes, "codehilite")) then
    local code = plain(node):gsub("\n$", "")
    if not markdown then return code .. "\n\n" end
    local language = ""
    for _, class in ipairs(classes) do
      language = class:match("^language%-(.+)$") or language
    end
    local fence = backticks(code, 3)
    return ("%s%s\n%s\n%s\n\n"):format(fence, language, code, fence)
  end
  if tag == "code" then
    local code = plain(node)
    if not markdown then return code end
    local fence = backticks(code, 1)
    local pad = (code:find("^[` ]") or code:find("[` ]$")) and " " or ""
    return fence .. pad .. code .. pad .. fence
  end
  if tag == "marimo-tex" then
    local tex = plain(node)
    for _, form in ipairs({ { "||(", "||)", "$" }, { "||[", "||]", "$$" } }) do
      if vim.startswith(tex, form[1]) and vim.endswith(tex, form[2]) then
        return form[3] .. tex:sub(#form[1] + 1, -#form[2] - 1) .. form[3]
      end
    end
    return tex
  end
  if tag == "marimo-ui-element" then
    local inner
    for _, child in ipairs(node.children) do
      if type(child) == "table" and vim.startswith(child.tag, "marimo-") then
        inner = child.tag
        break
      end
    end
    return slot(inner, markdown) .. (prose and "" or "\n")
  end
  if tag == "ol" or tag == "ul" then
    local items = {}
    for _, child in ipairs(node.children) do
      if type(child) == "table" and child.tag == "li" then
        local prefix = tag == "ol" and (#items + 1) .. ". " or (markdown and "- " or "• ")
        local item = vim.trim(represent(child, markdown, prose, depth + 1))
        items[#items + 1] = prefix .. item:gsub("\n", "\n" .. (" "):rep(#prefix))
      end
    end
    return table.concat(items, "\n") .. "\n\n"
  end
  if opaque[tag] then return attrs.title or opaque[tag] end
  if tag == "tr" then
    local values, header = {}, true
    for _, child in ipairs(node.children) do
      if type(child) == "table" and (child.tag == "td" or child.tag == "th") then
        values[#values + 1] = vim.trim(represent(child, markdown, prose, depth + 1)):gsub("\n", " ")
        header = header and child.tag == "th"
      end
    end
    local row = "| " .. table.concat(values, " | ") .. " |\n"
    if markdown and header and #values > 0 then row = row .. "|" .. (" --- |"):rep(#values) .. "\n" end
    return row
  end

  local parts = {}
  for _, child in ipairs(node.children) do
    if tag == "li" and type(child) == "table" and (child.tag == "ol" or child.tag == "ul") then parts[#parts + 1] = "\n" end
    parts[#parts + 1] = represent(child, markdown, prose, depth + 1)
  end
  local content = table.concat(parts)

  if vim.startswith(tag, "marimo-") and not content:find("%S") then return slot(tag, markdown) .. (prose and "" or "\n") end
  local level = tag:match("^h([1-6])$")
  if level then return (markdown and ("#"):rep(assert(tonumber(level))) .. " " or "") .. content .. "\n\n" end
  if tag == "p" or vim.tbl_contains(classes, "paragraph") then return content .. "\n\n" end
  if tag == "br" then return markdown and "  \n" or "\n" end
  if tag == "blockquote" then
    local quoted = {}
    for _, line in ipairs(vim.split(vim.trim(content), "\n", { plain = true })) do
      quoted[#quoted + 1] = "> " .. line
    end
    return table.concat(quoted, "\n") .. "\n\n"
  end
  if tag == "img" then return attrs.alt or "Image" end
  if tag == "div" or tag == "table" then
    if content == "" then return "" end
    return content:gsub("\n+$", "") .. (markdown and "\n\n" or "\n")
  end
  if markdown then
    if inline_markers[tag] then return inline_markers[tag] .. content .. inline_markers[tag] end
    if tag == "a" and attrs.href then
      return ("[%s](<%s>)"):format(content, attrs.href:gsub(">", "%%3E"):gsub("<", "%%3C"))
    end
  end
  return content
end

--- Whether marimo rendered this Markdown to HTML before sending it. Other
--- hosts may send literal Markdown, which passes through untouched.
local function rendered_markdown(raw)
  local head = raw:sub(1, 96):lower()
  return head:find("^%s*<span%s+class=[\"']markdown[%s\"']") ~= nil or head:find("^%s*<div%s+class=[\"']markdown[%s\"']") ~= nil
end

M.limit = 16000

--- Project an HTML or Markdown output.
---@param mime string
---@param raw string
---@return { text: string, markdown?: string }
function M.project(mime, raw)
  local rendered = rendered_markdown(raw)
  if mime == "text/markdown" and not rendered then
    local literal = raw:sub(1, M.limit)
    return { text = literal, markdown = literal }
  end
  local root = M.parse(raw)
  local prose = mime == "text/markdown" or rendered
  local result = { text = vim.trim(represent(root, false, prose, 0)):sub(1, M.limit) }
  if prose then result.markdown = represent(root, true, true, 0):gsub("%s+$", ""):sub(1, M.limit) end
  return result
end

return M
