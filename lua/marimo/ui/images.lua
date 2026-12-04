-- Draw PNG output under its cell, with the Kitty graphics protocol.
--
-- A terminal image sits at a screen position, not a buffer position, and the
-- terminal does not clip it to a window. So the notebook reserves blank rows
-- under the cell (`rows`), and `sync` keeps each image over the part of those
-- rows that is on screen: when a cell is partly scrolled out of the window,
-- the image is cropped to the rows that remain.
--
-- An image is sent to the terminal once and placed again only when the part
-- of it on screen changes. Redraws and window events keep placements in sync.

local api = vim.api

local M = {}

---@class marimo.ui.Placement Where an image is drawn.
---@field row integer Screen row of its first visible row.
---@field col integer
---@field rows integer Rows shown.
---@field skip integer Rows of the image hidden above the window's top.

---@class marimo.ui.Image An image the terminal holds.
---@field id integer
---@field png string The data it shows.
---@field at marimo.ui.Placement Where it was last placed.

--- Whether the terminal draws images. Nil until `detect` has an answer.
---@type boolean?
M.supported = nil

---@param control table<string, string|integer>
---@param payload? string
local function command(control, payload)
  local keys = vim.tbl_keys(control)
  table.sort(keys)
  local pairs_ = vim.tbl_map(function(key) return key .. "=" .. control[key] end, keys)
  return "\027_G" .. table.concat(pairs_, ",") .. (payload and ";" .. payload or "") .. "\027\\"
end

--- The terminal's side of the protocol. Tests replace it.
M.terminal = {
  --- Send a PNG, without showing it.
  ---@param id integer
  ---@param png string Base64, as the host sent it.
  transmit = function(id, png)
    local size = 4096
    for at = 1, #png, size do
      local more = at + size <= #png and 1 or 0
      local control = at == 1 and { a = "t", f = 100, t = "d", i = id, q = 2, m = more } or { m = more }
      api.nvim_ui_send(command(control, png:sub(at, at + size - 1)))
    end
  end,

  --- Show an image, or move the one already shown.
  ---@param id integer
  ---@param at marimo.ui.Placement
  ---@param crop? { y: integer, h: integer, w: integer } The part of the picture to show, in pixels.
  place = function(id, at, crop)
    -- One placement per image. `C=1` leaves the cursor alone and `q=2` asks
    -- for no reply. Only a height is given, so the terminal picks the width
    -- that keeps the picture's shape.
    local control = { a = "p", i = id, p = 1, C = 1, q = 2, r = at.rows }
    if crop then
      control.x, control.y, control.w, control.h = 0, crop.y, crop.w, crop.h
    end
    local move = ("\027[%d;%dH"):format(at.row, at.col)
    api.nvim_ui_send("\0277\027[?25l" .. move .. command(control) .. "\0278\027[?25h")
  end,

  --- Remove an image and free its data.
  ---@param id integer
  delete = function(id) api.nvim_ui_send(command({ a = "d", d = "I", i = id, q = 2 })) end,
}

--- Image ids are shared by every program in the terminal, so start from a
--- number derived from this process.
local next_id = 1000 + (vim.fn.getpid() % 4096) * 1024

local waiting ---@type fun()[]? Callers of `detect` while the terminal has yet to answer.

--- Ask the terminal, once, whether it draws images. `done` runs when the
--- answer is known, which is at once on later calls.
---@param done fun()
function M.detect(done)
  if M.supported ~= nil then return done() end
  if waiting then
    waiting[#waiting + 1] = done
    return
  end
  local function answer(supported)
    if M.supported ~= nil then return end
    M.supported = supported
    for _, callback in ipairs(waiting or {}) do
      callback()
    end
    waiting = nil
  end
  waiting = { done }
  local has_tty = vim.iter(api.nvim_list_uis()):any(function(ui) return (ui --[[@as table]]).stdout_tty == true end)
  if not has_tty then return answer(false) end
  -- Query with a one-pixel image. Any reply naming it means the protocol is
  -- understood; a terminal without it stays silent.
  local id = next_id
  api.nvim_create_autocmd("TermResponse", {
    callback = function(event)
      local reply = type(event.data) == "table" and event.data.sequence or ""
      if M.supported == nil and reply:find("^\027_G[^;]*i=" .. id .. "%D") then answer(true) end
      return M.supported ~= nil -- done listening
    end,
  })
  api.nvim_ui_send(command({ a = "q", i = id, s = 1, v = 1, t = "d", f = 24 }, "AAAA"))
  vim.defer_fn(function() answer(false) end, 1000)
end

---@return boolean
function M.enabled() return M.supported == true and require("marimo.config").options.inline_images end

--- The rows to draw under a cell for its picture: room for the image, or a
--- note that one is there.
---@param picture { rows: integer }
---@return marimo.Chunk[][]
function M.rows(picture)
  if not M.enabled() then return { { { "  ‹image›  :MarimoOpen", "Comment" } } } end
  local rows = {}
  for _ = 1, picture.rows do
    rows[#rows + 1] = { { "", "Normal" } }
  end
  return rows
end

--- Images on screen, by notebook and then cell id.
---@type table<marimo.ui.Notebook, table<string, marimo.ui.Image>>
local shown = setmetatable({}, { __mode = "k" })

--- Neovim returns a float's border as "none" or eight clockwise edge and
--- corner characters. An edge can be empty or carry its own highlight.
local function border_size(border, index)
  if type(border) ~= "table" then return 0 end
  local edge = border[index]
  if type(edge) == "table" then edge = edge[1] end
  return edge == "" and 0 or 1
end

--- Kitty picks the scaled width, so use the reserved output area for the
--- horizontal overlap and the visible image rows for the vertical overlap.
---@param nb marimo.ui.Notebook
local function covered(nb, top, bottom, left, right)
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local config = api.nvim_win_get_config(win)
    if config.relative ~= "" and not config.hide and not (nb.float and win == nb.float.win) then
      local info = vim.fn.getwininfo(win)[1]
      local height = info.height + info.winbar + border_size(config.border, 2) + border_size(config.border, 6)
      local width = info.width + border_size(config.border, 4) + border_size(config.border, 8)
      local same_rows = info.winrow < bottom and top < info.winrow + height
      if same_rows and info.wincol < right and left < info.wincol + width then return true end
    end
  end
  return false
end

--- The part of a cell's image rows that is on screen, if any.
---@param nb marimo.ui.Notebook
---@param win integer
---@param span marimo.Span
---@param cell marimo.CellView
---@return marimo.ui.Placement?
local function visible(nb, win, span, cell)
  local info = vim.fn.getwininfo(win)[1]
  local view, folded = api.nvim_win_call(win, function() return vim.fn.winsaveview(), vim.fn.foldclosed(span.bottom) ~= -1 end)
  if folded then return end
  local total = cell.image.rows
  local edge = vim.fn.screenpos(win, span.bottom, 1).row
  local top, skip
  if edge > 0 then
    top, skip = edge + 1 + #cell.output, 0 -- under the frame's bottom edge and the text rows
  elseif view.topline == span.bottom + 1 then
    -- The bottom edge has scrolled off, but the last `topfill` rows of the
    -- output under it still show at the top of the window.
    local showing = math.min(total, view.topfill)
    top, skip = info.winrow + view.topfill - showing, total - showing
  else
    return
  end
  local rows = math.min(total - skip, info.winrow + info.height - top)
  if rows <= 0 then return end
  local col = info.wincol + info.textoff + 2
  if covered(nb, top, top + rows, col, info.wincol + info.width) then return end
  return { row = top, col = col, rows = rows, skip = skip }
end

--- Take every image of a notebook off the screen.
---@param nb marimo.ui.Notebook
function M.clear(nb)
  for _, image in pairs(shown[nb] or {}) do
    M.terminal.delete(image.id)
  end
  shown[nb] = nil
end

--- Make the terminal's images match the notebook's frame and scroll position.
---@param nb marimo.ui.Notebook
function M.sync(nb)
  local frame = nb.frame
  local win = frame and M.enabled() and api.nvim_buf_is_valid(nb.buf) and nb:window()
  if not frame or not win or api.nvim_win_get_tabpage(win) ~= api.nvim_get_current_tabpage() then return M.clear(nb) end
  local images = shown[nb] or {}
  shown[nb] = images
  for id, image in pairs(images) do
    if not (frame.cells[id] and frame.cells[id].image) then
      M.terminal.delete(image.id)
      images[id] = nil
    end
  end
  for _, span in ipairs(frame.spans) do
    local cell, image = frame.cells[span.id], images[span.id]
    local picture = cell.image
    local at = picture and visible(nb, win, span, cell)
    if picture and not at then
      if image then M.terminal.delete(image.id) end
      images[span.id] = nil
    elseif picture and at then
      local crop
      if at.rows < picture.rows then
        crop = {
          y = math.floor(picture.height * at.skip / picture.rows),
          h = math.max(1, math.floor(picture.height * at.rows / picture.rows)),
          w = picture.width,
        }
      end
      if not image or image.png ~= picture.png then
        -- A new picture goes down before the old one comes off, so the cell
        -- is never blank in between.
        next_id = next_id + 1
        M.terminal.transmit(next_id, picture.png)
        M.terminal.place(next_id, at, crop)
        if image then M.terminal.delete(image.id) end
        images[span.id] = { id = next_id, png = picture.png, at = at }
      elseif not vim.deep_equal(image.at, at) then
        M.terminal.place(image.id, at, crop)
        image.at = at
      end
    end
  end
end

---@type table<marimo.ui.Notebook, true>
local scheduled = setmetatable({}, { __mode = "k" })

--- Every notebook that has asked for its images to be synced.
---@type table<marimo.ui.Notebook, true>
local notebooks = setmetatable({}, { __mode = "k" })

--- Sync a notebook's images once the current redraw or event has finished.
---@param nb marimo.ui.Notebook
function M.schedule(nb)
  notebooks[nb] = true
  if scheduled[nb] then return end
  scheduled[nb] = true
  vim.schedule(function()
    scheduled[nb] = nil
    M.sync(nb)
  end)
end

local group = api.nvim_create_augroup("marimo-images", { clear = true })

-- Opening a hover can cover a picture without changing focus or redrawing
-- the notebook underneath it.
api.nvim_create_autocmd({ "WinNew", "WinEnter", "WinClosed", "TabEnter" }, {
  group = group,
  callback = function()
    for nb in pairs(notebooks) do
      M.schedule(nb)
    end
  end,
})

-- A terminal may not keep images for a pane it stopped showing. Rex redraws a
-- pane from saved screen state, which holds text only, so a picture is gone
-- when its tab is shown again. Nothing tells Neovim that happened except
-- focus returning, so send every image again then.
api.nvim_create_autocmd({ "FocusGained", "VimResume" }, {
  group = group,
  callback = function()
    for nb in pairs(notebooks) do
      M.clear(nb)
      M.schedule(nb)
    end
  end,
})

return M
