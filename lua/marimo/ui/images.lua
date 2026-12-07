-- Display cell images using the Kitty graphics protocol.
--
-- The notebook reserves blank rows below the cell. The terminal places the
-- image at screen coordinates, so scrolling can change both its position and
-- how much of it fits in the window.
--
-- A hover or other popup can cover those rows. While it overlaps the output,
-- `sync` removes the image. When the area is clear, it sends the same PNG again.

local api = vim.api

local M = {}

---@class marimo.ui.Placement Visible portion of an image in terminal character cells.
---@field row integer First visible screen row, counted from one.
---@field col integer Leftmost screen column, counted from one.
---@field rows integer Number of visible image rows.
---@field skip integer Number of image rows cropped from the top.
---@field total integer Height of the scaled image before cropping, in screen rows.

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
  ---@param png string Base64-encoded PNG data.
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

--- Whether the terminal supports inline images and the user has enabled them.
---@return boolean
function M.enabled() return M.supported == true and require("marimo.config").options.inline_images end

local formats = { ["image/png"] = "png", ["image/jpeg"] = "jpeg", ["image/webp"] = "webp" }

--- Whether the renderer recognizes this MIME type, regardless of terminal support or installed tools.
---@param mime_type string
---@return boolean
function M.supports_format(mime_type) return formats[mime_type] ~= nil end

---@type table<marimo.protocol.Media, string|boolean> A base64 PNG on success, true while converting, or false if conversion is unavailable or failed.
local conversion_cache = setmetatable({}, { __mode = "k" })

---@class marimo.Picture
---@field png string Base64 PNG bytes.
---@field width integer Width in pixels.
---@field height integer Height in pixels.
---@field rows integer Height in terminal rows.
---@field offset integer Number of output rows before the image.

--- Prepare an image and size it for the notebook. PNG data is read directly.
--- JPEG and WebP convert in the background once per media record.
---
--- If conversion is pending, try the same image again on the next redraw.
--- If there is no picture and no conversion pending, try the next format.
---@param media marimo.protocol.Media An image recognized by `supports_format`, with base64 data or a base64 data URL.
---@param width integer Available width in terminal columns.
---@param offset integer Number of output rows before the image.
---@param request_redraw fun() The call that starts conversion schedules this callback on completion, including on failure.
---@return marimo.Picture? picture Image data, pixel dimensions, and reserved rows.
---@return boolean? pending True while conversion is running.
function M.picture(media, width, offset, request_redraw)
  if not M.enabled() then return end
  local format = formats[media.mimetype]
  local png = conversion_cache[media]
  if format == "png" then
    png = media.data:gsub("^data:image/png;base64,", "")
  elseif png == nil then
    png = vim.fn.executable("magick") == 1 and pcall(function()
      local bytes = vim.base64.decode((media.data:gsub("^data:" .. media.mimetype .. ";base64,", "")))
      -- Read the first frame so an animated WebP produces a single PNG.
      vim.system({ "magick", format .. ":-[0]", "-auto-orient", "png32:-" }, { stdin = bytes }, vim.schedule_wrap(function(result)
        conversion_cache[media] = result.code == 0 and vim.base64.encode(result.stdout) or false
        request_redraw()
      end))
    end)
    conversion_cache[media] = png
  end
  if type(png) ~= "string" then return nil, png end
  local ok, head = pcall(vim.base64.decode, png:sub(1, 32)) -- the first 24 bytes hold the size
  if not ok or head:sub(2, 4) ~= "PNG" or #head < 24 then return end
  local function int(at)
    local a, b, c, d = head:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  local w, h = int(17), int(21)
  if w == 0 or h == 0 then return end
  -- The terminal preserves the aspect ratio. Estimate the height that fits
  -- the available width using a terminal cell 0.4 times as wide as it is tall.
  local rows = math.max(1, math.min(14, math.floor(width * 0.4 * h / w)))
  return { png = png, rows = rows, width = w, height = h, offset = offset }
end

--- Images on screen, keyed by cell id and picture number within the cell.
---@type table<marimo.ui.Notebook, table<string, marimo.ui.Image>>
local shown = setmetatable({}, { __mode = "k" })

--- Return the thickness of one edge of a floating window, in screen cells.
---@param border string|(string|table)[]|nil Border returned by `nvim_win_get_config`.
---@param index 2|4|6|8 Top, right, bottom, or left in Neovim's clockwise border array.
---@return 0|1
local function border_thickness(border, index)
  if type(border) ~= "table" then return 0 end
  local edge = border[index]
  if type(edge) == "table" then edge = edge[1] end
  return edge == "" and 0 or 1
end

--- Find where the visible image rows fit in the notebook window.
---@param nb marimo.ui.Notebook
---@param win integer
---@param span marimo.Span
---@param picture marimo.Picture
---@return marimo.ui.Placement? placement Nil if no rows are visible or a popup overlaps the image.
local function visible_placement(nb, win, span, picture)
  local info = vim.fn.getwininfo(win)[1]
  if api.nvim_win_call(win, function() return vim.fn.foldclosed(span.header) ~= -1 end) then return end
  local first = span.bottom + 1 + picture.offset
  local skip = math.max(0, info.topline - first)
  if skip >= picture.rows then return end
  local top = vim.fn.screenpos(win, first + skip, 1).row
  if top == 0 then return end
  local rows = math.min(picture.rows - skip, info.winrow + info.height - top)
  if rows <= 0 then return end
  local col = info.wincol + info.textoff + 2
  -- The terminal chooses the scaled width. Even a narrow image uses the full
  -- reserved output width for this overlap check.
  for _, other_win in ipairs(api.nvim_tabpage_list_wins(0)) do
    local config = api.nvim_win_get_config(other_win)
    if config.relative ~= "" and not config.hide and not (nb.float and other_win == nb.float.win) then
      local popup = vim.fn.getwininfo(other_win)[1]
      local height = popup.height + popup.winbar + border_thickness(config.border, 2) + border_thickness(config.border, 6)
      local width = popup.width + border_thickness(config.border, 4) + border_thickness(config.border, 8)
      local rows_overlap = popup.winrow < top + rows and top < popup.winrow + height
      if rows_overlap and popup.wincol < info.wincol + info.width and col < popup.wincol + width then return end
    end
  end
  return { row = top, col = col, rows = rows, skip = skip, total = picture.rows }
end

--- Take every image of a notebook off the screen.
---@param nb marimo.ui.Notebook
function M.clear(nb)
  for _, image in pairs(shown[nb] or {}) do
    M.terminal.delete(image.id)
  end
  shown[nb] = nil
end

--- Update terminal images to match the notebook output and visible windows.
---@param nb marimo.ui.Notebook
function M.sync(nb)
  local frame = nb.frame
  local win = frame and M.enabled() and api.nvim_buf_is_valid(nb.buf) and nb:window()
  if not frame or not win or api.nvim_win_get_tabpage(win) ~= api.nvim_get_current_tabpage() then return M.clear(nb) end
  local previous, visible = shown[nb] or {}, {}
  for _, span in ipairs(frame.spans) do
    for i, picture in ipairs(span.output.pictures) do
      local at = visible_placement(nb, win, span, picture)
      if at then
        local key = span.id .. ":" .. i
        local image = previous[key]
        local crop
        if at.rows < picture.rows then
          crop = {
            y = math.floor(picture.height * at.skip / picture.rows),
            h = math.max(1, math.floor(picture.height * at.rows / picture.rows)),
            w = picture.width,
          }
        end
        if image and image.png == picture.png then
          previous[key] = nil
          if not vim.deep_equal(image.at, at) then M.terminal.place(image.id, at, crop) end
          image.at = at
          visible[key] = image
        else
          next_id = next_id + 1
          M.terminal.transmit(next_id, picture.png)
          M.terminal.place(next_id, at, crop)
          visible[key] = { id = next_id, png = picture.png, at = at }
        end
      end
    end
  end
  -- Place replacements before retiring old images to avoid a blank frame.
  for _, image in pairs(previous) do M.terminal.delete(image.id) end
  shown[nb] = visible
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
