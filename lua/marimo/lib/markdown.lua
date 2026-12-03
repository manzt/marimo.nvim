-- Markdown as highlighted, word-wrapped rows.
--
-- Output is drawn in virtual lines, which get no syntax highlighting and wrap
-- mid-word. So this reads the Markdown syntax tree, emits highlight chunks,
-- and wraps them at the notebook's width itself.

local M = {}

---@alias marimo.Chunk { [1]: string, [2]: string } Text and its highlight group.

local styles = {
  strong_emphasis = "@markup.strong",
  emphasis = "@markup.italic",
  code_span = "@markup.raw",
  link_text = "@markup.link.label",
  code_fence_content = "@markup.raw.block",
}
local hidden = { emphasis_delimiter = true, code_span_delimiter = true }

--- Append highlighted pieces of `source` to `chunks`, dropping the markup.
---@param source string
---@param lang "markdown"|"markdown_inline"
---@param chunks marimo.Chunk[]
---@param base string The highlight for unstyled text.
local function highlight(source, lang, chunks, base)
  local ok, parser = pcall(vim.treesitter.get_string_parser, source, lang)
  if not ok then
    chunks[#chunks + 1] = { source, base }
    return
  end
  local function emit(from, to, hl)
    if from < to then chunks[#chunks + 1] = { source:sub(from + 1, to), hl } end
  end
  local function visit(node, hl)
    local kind = node:type()
    if hidden[kind] then return end
    local _, _, start = node:start()
    local _, _, stop = node:end_()
    if kind == "inline" and lang == "markdown" then
      return highlight(source:sub(start + 1, stop), "markdown_inline", chunks, hl)
    elseif kind == "atx_heading" then
      local level = node:named_child(0):type():match("h(%d)")
      hl = "@markup.heading." .. (level or 1) .. ".markdown"
      local title = node:field("heading_content")[1]
      if title then
        visit(title, hl)
        local _, _, finish = title:end_()
        return emit(finish, stop, hl)
      end
    elseif kind:match("^atx_h%d_marker$") then
      return
    elseif kind == "inline_link" then
      for child in node:iter_children() do
        if child:type() == "link_text" then return visit(child, "@markup.link.label") end
      end
    elseif kind == "backslash_escape" then
      return emit(start + 1, stop, hl)
    end
    hl = styles[kind] or hl
    local pos = start
    for child in node:iter_children() do
      if child:named() then
        local _, _, child_start = child:start()
        local _, _, child_stop = child:end_()
        emit(pos, child_start, hl)
        visit(child, hl)
        pos = child_stop
      end
    end
    emit(pos, stop, hl)
  end
  visit(parser:parse()[1]:root(), base)
end

M.max_rows = 32

--- Rows of highlight chunks, wrapped at `width` display cells.
---@param source string
---@param width integer
---@return marimo.Chunk[][]
function M.rows(source, width)
  local chunks = {}
  highlight(source, "markdown", chunks, "Normal")
  local rows, row, used, spaces = {}, {}, 0, ""
  local function newline()
    rows[#rows + 1] = row
    row, used, spaces = {}, 0, ""
  end
  local function append(text, hl, size)
    local last = row[#row]
    if last and last[2] == hl then
      last[1] = last[1] .. text
    else
      row[#row + 1] = { text, hl }
    end
    used = used + size
  end
  local function full()
    if #rows < M.max_rows then return false end
    rows[#rows + 1] = { { "…  :MarimoOutput", "Comment" } }
    return true
  end
  for _, chunk in ipairs(chunks) do
    local text, hl = chunk[1], chunk[2]
    local pos = 1
    while pos <= #text do
      if full() then return rows end
      local char = text:sub(pos, pos)
      if char == "\n" then
        newline()
        pos = pos + 1
      elseif char == " " or char == "\t" then
        local stop = text:find("[^ \t]", pos) or (#text + 1)
        spaces = spaces .. text:sub(pos, stop - 1):gsub("\t", "    ")
        pos = stop
      else
        local stop = text:find("[ \t\n]", pos) or (#text + 1)
        local word = text:sub(pos, stop - 1)
        local size = vim.fn.strdisplaywidth(word)
        if used > 0 and used + #spaces + size > width then newline() end
        if #spaces > 0 then
          append(spaces:sub(1, width - 1), hl, math.min(#spaces, width - 1))
          spaces = ""
        end
        if size <= width - used then
          append(word, hl, size)
        else
          -- A word wider than the window breaks between characters.
          for _, piece in ipairs(vim.fn.split(word, [[\zs]])) do
            local cells = vim.fn.strdisplaywidth(piece)
            if used > 0 and used + cells > width then newline() end
            append(piece, hl, cells)
            if full() then return rows end
          end
        end
        pos = stop
      end
    end
  end
  if #row > 0 then newline() end
  return rows
end

return M
