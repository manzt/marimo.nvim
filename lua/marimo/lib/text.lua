-- Line-level diffing for cell source: minimal hunks, a three-way merge, and
-- carrying a row across an edit. Pure; `ui/` applies the hunks to buffers.

local M = {}

---@class marimo.Hunk
---@field start integer Zero-based first line replaced.
---@field stop integer Zero-based line after the last one replaced.
---@field lines string[] The replacement.

--- The hunks that turn `old` into `new`.
---@param old string[]
---@param new string[]
---@return marimo.Hunk[]
function M.hunks(old, new)
  local indices = vim.text.diff(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n", {
    result_type = "indices",
    algorithm = "histogram",
  })
  local hunks = {}
  for _, index in ipairs(indices --[[@as integer[][] ]]) do
    local a, count, b, added = unpack(index)
    local start = count == 0 and a or a - 1
    local lines = {}
    for row = b, b + added - 1 do
      lines[#lines + 1] = new[row]
    end
    hunks[#hunks + 1] = { start = start, stop = start + count, lines = lines }
  end
  return hunks
end

--- The lines of `new` that are not in `old`, as a set of one-based line numbers.
---@param old string[]
---@param new string[]
---@return table<integer, true>
function M.added(old, new)
  local indices = vim.text.diff(table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n", {
    result_type = "indices",
    algorithm = "histogram",
  })
  local rows = {}
  for _, index in ipairs(indices --[[@as integer[][] ]]) do
    for row = index[3], index[3] + index[4] - 1 do
      rows[row] = true
    end
  end
  return rows
end

---@param text string
---@return string[]
function M.lines(text)
  return vim.split(text, "\n", { plain = true })
end

--- Merge two edits of the same original. Changes to different lines combine.
--- Overlapping replacements, or different inserts at one position, need a
--- person and return nil.
---@param original string
---@param ours string
---@param theirs string
---@return string?
function M.merge(original, ours, theirs)
  local base = M.lines(original)
  local local_hunks = M.hunks(base, M.lines(ours))
  local all = vim.deepcopy(local_hunks)
  for _, remote in ipairs(M.hunks(base, M.lines(theirs))) do
    local duplicate = false
    for _, mine in ipairs(local_hunks) do
      if vim.deep_equal(remote, mine) then
        duplicate = true
        break
      end
      local overlap = remote.start < mine.stop and mine.start < remote.stop
      local same_insert = remote.start == remote.stop and mine.start == mine.stop and remote.start == mine.start
      if overlap or same_insert then return nil end
    end
    if not duplicate then all[#all + 1] = remote end
  end
  -- Apply from the bottom up so earlier hunks keep their positions.
  table.sort(all, function(a, b) return a.start > b.start or (a.start == b.start and a.stop > b.stop) end)
  for _, hunk in ipairs(all) do
    for _ = hunk.start + 1, hunk.stop do
      table.remove(base, hunk.start + 1)
    end
    for row = #hunk.lines, 1, -1 do
      table.insert(base, hunk.start + 1, hunk.lines[row])
    end
  end
  return table.concat(base, "\n")
end

--- Where a zero-based row of `before` lands in `after`.
---@param row integer
---@param before string[]
---@param after string[]
---@return integer
function M.translate(row, before, after)
  local delta = 0
  for _, hunk in ipairs(M.hunks(before, after)) do
    if row < hunk.start then break end
    if row < hunk.stop then return hunk.start + delta + math.min(row - hunk.start, math.max(0, #hunk.lines - 1)) end
    delta = delta + #hunk.lines - (hunk.stop - hunk.start)
  end
  return row + delta
end

return M
