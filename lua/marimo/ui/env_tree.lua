-- Expanded descendants are real, searchable lines in the package buffer.
-- Their tree connectors cannot occur in a PEP 508 requirement. Keep the exact
-- generated text so only those lines are omitted when writing the manifest.
local Tree = {}
Tree.__index = Tree
local branches = vim.api.nvim_create_namespace("marimo.env.branches")

function Tree.package_name(row)
  local text = row:gsub("^%s*↑ ", "")
  return ((text:match("^%s*([%w_.-]+)") or ""):lower():gsub("[-_.]+", "-"))
end

function Tree.new(snapshot, previous)
  local self = setmetatable({ nodes = snapshot.nodes, roots = {}, generated = {}, expanded = previous and previous.expanded or {} }, Tree)
  for _, key in ipairs(snapshot.roots) do self.roots[Tree.package_name(key)] = key end
  return self
end

function Tree:declarations(lines, buf)
  local draft, positions, protected = {}, {}, {}
  if buf then
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, branches, 0, -1, { details = true })) do
      if not mark[4].invalid then protected[mark[2] + 1] = true end
    end
  end
  for i, line in ipairs(lines) do
    if not self.generated[line] then
      if protected[i] then return draft, positions, i end
      draft[#draft + 1] = line
      positions[#draft] = i
    end
  end
  return draft, positions
end

function Tree:mark(buf)
  local api = vim.api
  api.nvim_buf_clear_namespace(buf, branches, 0, -1)
  for i, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if self.generated[line] then
      api.nvim_buf_set_extmark(buf, branches, i - 1, 0, {
        end_row = i, end_col = 0, invalidate = true, right_gravity = true, end_right_gravity = false,
      })
    end
  end
end

function Tree:layout(draft)
  local lines, items = {}, {}
  local function visit(text, key, path, parent, prefix, branch, tail, ancestors)
    local label, version = (key or ""):match("^(.-)==(.+)$")
    local children = key and self.nodes[key] or {}
    local cycle = key and ancestors[key]
    local expandable = #children > 0 and not cycle
    local expanded = expandable and self.expanded[path] or false
    local lead
    if parent then
      lead = prefix .. branch .. (expandable and (expanded and "▾ " or "▸ ") or "  ")
      text = lead .. (label or key) .. (version and "  " .. version or "") .. (cycle and " ↩" or "")
      self.generated[text] = { lead = lead, key = key }
    end
    lines[#lines + 1] = text
    local at = #lines
    items[at] = { key = key, path = path, parent = parent, expandable = expandable, expanded = expanded, lead = lead }
    if not expanded then return end
    ancestors[key] = true
    for i, child in ipairs(children) do
      local last = i == #children
      visit(nil, child, path .. "/" .. Tree.package_name(child), at, prefix .. tail, last and "└─ " or "├─ ", last and "   " or "│  ", ancestors)
    end
    ancestors[key] = nil
  end
  for _, row in ipairs(draft) do
    local name = Tree.package_name(row)
    visit(row, self.roots[name], name, nil, "", "", "", {})
  end
  return lines, items
end

-- Change only the lines that differ so opening a branch keeps the package and
-- cursor in place. A disclosure does not mark an otherwise clean draft dirty.
function Tree:render(buf, join_edit)
  local api = vim.api
  local old = api.nvim_buf_get_lines(buf, 0, -1, false)
  local draft, _, invalid = self:declarations(old, buf)
  if invalid then return {} end
  local new, items = self:layout(draft)
  local first, old_last, new_last = 1, #old, #new
  while first <= old_last and first <= new_last and old[first] == new[first] do first = first + 1 end
  while old_last >= first and new_last >= first and old[old_last] == new[new_last] do
    old_last, new_last = old_last - 1, new_last - 1
  end
  if first <= old_last or first <= new_last then
    local dirty = vim.bo[buf].modified
    if join_edit then api.nvim_buf_call(buf, function() pcall(vim.cmd.undojoin) end) end
    api.nvim_buf_set_lines(buf, first - 1, old_last, false, vim.list_slice(new, first, new_last))
    vim.bo[buf].modified = dirty
    self:mark(buf)
  end
  return items
end

function Tree:move(buf, win, action)
  local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  local at = vim.api.nvim_win_get_cursor(win)[1]
  local items = self:render(buf)
  local item = items[at]
  if not item then return end
  if action == "left" and not item.expanded then
    at = item.parent or at
  elseif action == "right" and item.expanded then
    at = at + 1
  elseif item.expandable then
    self.expanded[item.path] = not item.expanded or nil
    self:render(buf, true)
  end
  if at == view.lnum then vim.api.nvim_win_call(win, function() vim.fn.winrestview(view) end)
  else vim.api.nvim_win_set_cursor(win, { at, 0 }) end
end

return Tree
