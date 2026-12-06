-- Translate a manifest diff into signs and cursor-line notes for the draft.
local package_name = require("marimo.env.tree").package_name
local M = {}

local function hunks(before, after)
  if before == after then return {} end
  return vim.text.diff(before, after, { result_type = "indices" }) --[[@as integer[][] ]]
end

---@class marimo.env.Change
---@field added boolean Whether the line was added to the draft.
---@field note? string Description to display when the cursor is on this requirement.

--- Compare two manifest texts. A deletion still counts as a change when
--- there is no line left in the draft to mark.
---@param before string
---@param after string
---@return table<integer, marimo.env.Change> changed Changes by one-based draft row.
---@return boolean pending
function M.manifest(before, after)
  local diff = hunks(before, after)
  local changed = {}
  for _, h in ipairs(diff) do
    for offset = 0, h[4] - 1 do
      changed[h[3] + offset] = { added = offset >= h[2] }
    end
  end
  return changed, #diff > 0
end

local function as_text(rows)
  return #rows > 0 and table.concat(rows, "\n") .. "\n" or ""
end

-- A name can appear more than once with different environment markers.
local function take_original(candidates, row)
  if not candidates or #candidates == 0 then return end
  local marker = row:match("(;.*)$")
  local matching
  for i, original in ipairs(candidates) do
    if original == row then return table.remove(candidates, i) end
    if not matching and original:match("(;.*)$") == marker then matching = i end
  end
  return table.remove(candidates, matching or 1)
end

local function describe(row, old, action)
  local note
  if not old then
    note = "new requirement"
  elseif old ~= row then
    local constraint = old:match("^[%w_.-]+%s*([<>=~!].*)$")
    note = "was " .. (constraint or old)
  end
  local intent = ({ upgrade = "upgrade on sync", pin = "resolve version on sync" })[action]
  if intent then note = note and (note .. " · " .. intent) or intent end
  return { added = old == nil, note = note or "moved requirement" }
end

--- Describe edits to direct requirements and package operations awaiting sync.
---@param original string[] Requirements in the last host snapshot.
---@param declarations string[] Editable lines, including blank lines and upgrade requests.
---@param positions integer[] Buffer row for each declaration.
---@param actions? marimo.env.Actions
---@return table<integer, marimo.env.Change> changed Changes by one-based buffer row.
---@return boolean pending
function M.packages(original, declarations, positions, actions)
  local base = vim.tbl_map(vim.trim, original)
  local draft, at = {}, {}
  for i, line in ipairs(declarations) do
    local row = vim.trim(line)
    if row ~= "" then
      draft[#draft + 1] = row
      at[#draft] = positions[i]
    end
  end
  local diff = hunks(as_text(base), as_text(draft))
  local removed = {}
  for _, h in ipairs(diff) do
    for i = h[1], h[1] + h[2] - 1 do
      local name = package_name(base[i])
      removed[name] = removed[name] or {}
      table.insert(removed[name], base[i])
    end
  end
  local changed = {}
  for _, h in ipairs(diff) do
    for i = h[3], h[3] + h[4] - 1 do
      local row, upgrade = draft[i]:gsub("^↑%s+", "")
      local old = take_original(removed[package_name(row)], row)
      changed[at[i]] = describe(row, old, upgrade > 0 and "upgrade" or (actions and actions[row]))
    end
  end
  -- An interrupted install may already have saved the new declaration.
  for i, row in ipairs(draft) do
    if actions and actions[row] and not changed[at[i]] then changed[at[i]] = describe(row, row, actions[row]) end
  end
  return changed, #diff > 0 or next(changed) ~= nil
end

return M
