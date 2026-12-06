-- Edit the running notebook's sandbox. Each notebook owns one panel. Its
-- buffers hold the user's draft even when the panel window is closed.
local api = vim.api
local host = require("marimo.env.host")
local effects = require("marimo.effects")
local palette = require("marimo.ui.palette")
local tree = require("marimo.env.tree")
local changes = require("marimo.env.changes")
local marks = api.nvim_create_namespace("marimo.env")
local diagnostics = api.nvim_create_namespace("marimo.env.errors")
---@class (partial) marimo.ui.Notebook
---@field env? marimo.env.Panel

---@class marimo.env.Snapshot
---@field manifest string TOML read from the notebook's source file.
---@field rows string[] Direct requirements in manifest order.
---@field backend string Sandbox package manager.
---@field roots string[] Installed package keys at the root of the dependency tree.
---@field nodes table<string, string[]> Dependencies by installed package key, such as `click==8.1`.

---@alias marimo.env.Actions table<string, "pin"|"upgrade"> Operations still to apply, keyed by requirement text.
---@alias marimo.env.View "rows"|"manifest"|"review"|"help"
---@alias marimo.env.Operation "read"|"manifest"|"review"|"write"

---@class marimo.env.Panel
---@field nb marimo.ui.Notebook
---@field buffers table<marimo.env.View, integer>
---@field win? integer Present while the panel is visible.
---@field mode marimo.env.View
---@field busy? marimo.env.Operation The action awaiting a host reply.
---@field snapshot? marimo.env.Snapshot Base for the next preview or write.
---@field tree? marimo.env.Tree
---@field check_request? fun() Reads new host records for the pending request. Cleared when the request finishes.
local Panel = {}
Panel.__index = Panel

local function lines(buf) return api.nvim_buf_get_lines(buf, 0, -1, false) end
local function replace(buf, value)
  vim.bo[buf].modifiable = true
  if not vim.deep_equal(lines(buf), value) then api.nvim_buf_set_lines(buf, 0, -1, false, value) end
  vim.bo[buf].modified = false
end
local function bind(buf, key, func, desc, mode)
  vim.keymap.set(mode or "n", key, func, { buffer = buf, silent = true, desc = "marimo: " .. desc })
end
local help = {
  { key = "?", desc = "Toggle help" }, { key = "o / O", desc = "Add a requirement" },
  { key = "dd", desc = "Remove a requirement" }, { key = "U", desc = "Toggle upgrade" },
  { key = "<CR>", desc = "Inspect dependencies or toggle a branch" },
  { key = "l / h", desc = "Open a branch or return to its parent" },
  { key = "<Tab>", desc = "Review changes" }, { key = "M", desc = "Edit manifest" },
  { key = "S", desc = "Sync environment" }, { key = "R", desc = "Reload from host" },
  { key = "q / <Esc>", desc = "Return or close" },
}

local header = api.nvim_create_namespace("marimo.env.header")
local sections = { rows = "Packages:", review = "Changes:", manifest = "Manifest:" }

function Panel:changes()
  if not self.snapshot or self.mode == "help" then return {}, false end
  if self.mode == "manifest" then
    local changed, pending = changes.manifest(self.snapshot.manifest .. "\n", table.concat(lines(self.buffers.manifest), "\n") .. "\n")
    for _, row in ipairs(self.snapshot.rows) do
      if self.raw_actions and self.raw_actions[vim.trim(row)] then pending = true end
    end
    return changed, pending
  end
  local draft, positions = self.tree:declarations(lines(self.buffers.rows))
  return changes.packages(self.snapshot.rows, draft, positions, self.actions)
end

-- Keep the action visible in the border when its heading scrolls away.
function Panel:draw_footer()
  if not self.win or not self.snapshot then return end
  local footer = {}
  if self.status and #self.status > 0 then
    local view = api.nvim_win_call(self.win, vim.fn.winsaveview)
    if view.topline > 1 or view.topfill < self.section_depth then footer = vim.list_slice(self.status) end
  end
  local path = self.nb.program.model.book.path
  footer[#footer + 1] = { (" %s · %s "):format(vim.fs.basename(path), self.snapshot.backend), "MarimoPickerDim" }
  if not vim.deep_equal(self.footer, footer) then
    api.nvim_win_set_config(self.win, { footer = footer, footer_pos = "right" })
    self.footer = footer
  end
end

-- Neovim opens at the first editable line. Include the virtual lines above it
-- when the cursor returns to the top, while preserving ordinary scrolling.
function Panel:show_header()
  if not self.win or not api.nvim_win_is_valid(self.win) then return end
  api.nvim_win_call(self.win, function()
    local view = vim.fn.winsaveview()
    if view.lnum == 1 and view.topline == 1 and view.topfill ~= self.header_height then
      vim.fn.winrestview({ topline = 1, topfill = self.header_height })
    end
  end)
end

function Panel:draw_header()
  if not self.win or not api.nvim_win_is_valid(self.win) then return end
  local mode, buf = self.mode, self.buffers[self.mode]
  local width = api.nvim_win_get_width(self.win)
  local indent, heading = palette.heading(width, "Environment", mode == "help" and "the environment" or nil)
  table.insert(heading, 1, { (" "):rep(indent), "NormalFloat" })
  local top = { {}, heading, {} }
  self.status = {}
  if sections[mode] then
    local title = mode == "review" and self.review_title or sections[mode]
    local section = { { "  " .. title, "MarimoPickerHeading" } }
    if self.busy ~= "write" and (self.staged or self.sync_incomplete) then
      self.status = { { "  S", "MarimoPickerBold" }, { " to sync", "MarimoPickerDim" } }
    end
    if self.notice then self.status[#self.status + 1] = { "  " .. self.notice:match("^[^\r\n]*"), self.notice_hl } end
    vim.list_extend(section, self.status)
    top[#top + 1] = section
    if mode ~= "rows" then top[#top + 1] = {} end
    if api.nvim_win_get_height(self.win) < 8 then top = { heading, section } end
    self.section_depth = top[#top] == section and 1 or 2
  end
  api.nvim_buf_set_extmark(buf, header, 0, 0, {
    id = 1, virt_lines = top, virt_lines_above = true, virt_lines_leftcol = true, right_gravity = false,
  })
  self.header_height = math.min(#top, api.nvim_win_get_height(self.win) - 1)
  self:show_header()
  self:draw_footer()
end

--- Show package manager progress while a write is pending.
---@param text string
function Panel:progress(text)
  if self.disposed or self.busy ~= "write" then return end
  self.notice, self.notice_hl = text, "MarimoPickerDim"
  self:draw_header()
end

function Panel:draw_sign(buf, i, change)
  api.nvim_buf_set_extmark(buf, marks, i - 1, 0, {
    sign_text = "▏", sign_hl_group = change.added and self.add_hl or self.change_hl, priority = 2,
  })
end

function Panel:draw_package(buf, i, row)
  local prefix_bytes = self.tree.branch_prefix_bytes[row]
  if prefix_bytes then
    api.nvim_buf_set_extmark(buf, marks, i - 1, 0, { end_col = prefix_bytes, hl_group = "MarimoPickerDim" })
    local suffix = row:find("  ", prefix_bytes + 1, true)
    if suffix then api.nvim_buf_set_extmark(buf, marks, i - 1, suffix - 1, { end_col = #row, hl_group = "MarimoPickerDim" }) end
    return
  end
  local name = tree.package_name(row)
  local key = self.tree.roots[name]
  local change = self.changed[i]
  if change then self:draw_sign(buf, i, change) end
  if key and #(self.snapshot.nodes[key] or {}) > 0 then
    -- Reserve the first sign slot so staging never moves the disclosure.
    if not change then api.nvim_buf_set_extmark(buf, marks, i - 1, 0, { sign_text = " ", priority = 2 }) end
    api.nvim_buf_set_extmark(buf, marks, i - 1, 0, {
      sign_text = self.tree.expanded[name] and "▾" or "▸", sign_hl_group = "MarimoPickerDim", priority = 1,
    })
  end
  local version = key and key:match("==(.+)$")
  local note = self.selected_row == i and change and change.note
  if not version and not note then return end
  local detail = version and note and (version .. "   " .. note) or version or note
  local opts = { virt_text = { { detail, "MarimoPickerDim" } }, virt_text_pos = "eol" }
  if vim.fn.strdisplaywidth(row) + 3 < self.version_col then
    opts.virt_text_win_col = self.version_col
  else
    opts.virt_text[1][1] = "  " .. detail
  end
  api.nvim_buf_set_extmark(buf, marks, i - 1, 0, opts)
end

function Panel:select_row()
  if not self.win or self.mode ~= "rows" or not self.tree then return end
  local at = api.nvim_win_get_cursor(self.win)[1]
  local last = self.selected_row
  if at == last then return end
  self.selected_row = at
  local buf = self.buffers.rows
  for _, i in ipairs({ last, at }) do
    if self.changed[i] then
      local row = api.nvim_buf_get_lines(buf, i - 1, i, false)[1]
      if row then
        api.nvim_buf_clear_namespace(buf, marks, i - 1, i)
        self:draw_package(buf, i, row)
      end
    end
  end
end

function Panel:draw()
  if not self.win then return end
  self.changed, self.staged = self:changes()
  self:draw_header()
  if self.mode ~= "rows" and self.mode ~= "manifest" then return end
  local buf = self.buffers[self.mode]
  api.nvim_buf_clear_namespace(buf, marks, 0, -1)
  self.add_hl = vim.fn.hlexists("GitSignsAdd") == 1 and "GitSignsAdd" or "Added"
  self.change_hl = vim.fn.hlexists("GitSignsChange") == 1 and "GitSignsChange" or "Changed"
  if self.mode == "manifest" then
    for i, change in pairs(self.changed) do self:draw_sign(buf, i, change) end
  elseif self.snapshot then
    self.selected_row = api.nvim_win_get_cursor(self.win)[1]
    local width = api.nvim_win_get_width(self.win)
    self.version_col = math.min(math.floor(width * 0.6), width - 26)
    for i, row in ipairs(lines(buf)) do self:draw_package(buf, i, row) end
  end
end

function Panel:view(mode)
  self.mode = mode
  if self.win and api.nvim_win_is_valid(self.win) then
    if api.nvim_win_get_buf(self.win) ~= self.buffers[mode] then api.nvim_win_set_buf(self.win, self.buffers[mode]) end
    local wo = vim.wo[self.win]
    wo.wrap, wo.cursorline, wo.number, wo.relativenumber = false, true, false, false
    wo.signcolumn = ({ rows = "yes:2", manifest = "yes:1" })[mode] or "no"
    wo.statuscolumn = ({ rows = "  %s", manifest = "%s", review = "  " })[mode] or ""
  end
  self:draw()
end

--- Read the environment, preview the draft, or sync it to the kernel.
--- A preview opens the requested view once the host has validated the draft.
---@param action marimo.env.Operation
function Panel:request(action)
  if self.busy then return end
  if action ~= "read" and not self.snapshot then return end
  local operation = ({ manifest = "preview", review = "preview", write = "write", read = "read" })[action]
  local payload = { operation = operation }
  if operation ~= "read" then
    payload.previous = self.snapshot.manifest
    if self.mode == "manifest" then
      payload.manifest = table.concat(lines(self.buffers.manifest), "\n")
      payload.actions = self.raw_actions
    else
      local invalid
      payload.lines, self.row_positions, invalid = self.tree:declarations(lines(self.buffers.rows), self.buffers.rows)
      if invalid then
        local why = "Only direct requirements can be edited. Undo the change to this dependency."
        self.write_error = why
        vim.diagnostic.set(diagnostics, self.buffers.rows, { { lnum = invalid - 1, col = 0, message = why } })
        self.notice, self.notice_hl = why, "DiagnosticError"
        self.notice_tick = api.nvim_buf_get_changedtick(self.buffers.rows)
        self:draw()
        return
      end
      payload.actions = self.actions
    end
  end
  self.busy, self.notice, self.notice_tick = action, nil, nil
  for _, buf in pairs(self.buffers) do vim.bo[buf].modifiable = false end
  host.request(self, payload, operation ~= "read" and self.runtime or nil)
end

-- The resolver can reorder declarations and change the size of open branches.
-- Keep the selected path at its screen offset, including when a pin changes.
local function follow_package(view, before, after)
  local selected = before[view.lnum]
  if not selected or selected.path == "" then return end
  local closest
  for i, item in ipairs(after) do
    if item.path == selected.path and (not closest or math.abs(i - view.lnum) < math.abs(closest - view.lnum)) then
      closest = i
    end
  end
  if closest and closest ~= view.lnum then
    view.topline = math.max(1, view.topline + closest - view.lnum)
    view.lnum = closest
  end
end

--- Apply the reply to the pending action. A failed sync can still return a
--- saved manifest and the package operations left to retry.
---@param answer marimo.env.Reply
function Panel:receive(answer)
  if self.disposed then
    -- A wiped panel keeps its request until the host replies. It is now safe to reopen.
    if self.nb.env == self then self.nb.env, self.nb.program.on_host_change = nil, nil end
    return
  end
  local action = self.busy
  self.busy = nil
  self.write_error = action == "write" and answer.error or nil
  local buffers = self.buffers
  self.notice, self.notice_hl = answer.error, "DiagnosticError"
  local place
  if answer.snapshot then
    -- Capture on receipt: the user can scroll while an S sync is running.
    if self.win and (action == "write" or self.mode == "rows") then
      place = api.nvim_win_call(self.win, vim.fn.winsaveview)
    end
    local old_tree = self.tree
    self.snapshot, self.runtime, self.actions = answer.snapshot, answer.runtime, answer.actions
    self.sync_incomplete = action == "write" and answer.error ~= nil
    self.tree = tree.new(self.snapshot, old_tree)
    local rows, items = self.tree:layout(self.snapshot.rows)
    -- A refresh at the top shows the new first package, even if the old
    -- first package moved further down the list.
    if place and self.mode == "rows" and old_tree and (action == "write" or place.lnum > 1) then
      local _, before = old_tree:layout(old_tree:declarations(lines(buffers.rows)))
      follow_package(place, before, items)
    end
    replace(buffers.rows, rows)
    self.tree:mark(buffers.rows)
    vim.bo[buffers.manifest].modified = false
    vim.diagnostic.reset(diagnostics, buffers.rows)
    if action == "write" and self.mode == "manifest" then
      replace(buffers.manifest, vim.split(self.snapshot.manifest, "\n", { plain = true }))
      self.raw_actions = answer.actions
    elseif action == "write" and self.mode == "review" then
      self.review_title = answer.error and "Sync incomplete:" or "Synced changes:"
    elseif self.mode ~= "rows" then
      self:view("rows")
    end
    if not answer.error and action == "write" then self.notice, self.notice_hl = "Environment synced", "MarimoPickerReady" end
  elseif answer.issues and self.mode ~= "manifest" then
    local errors = {}
    for _, issue in ipairs(answer.issues) do
      errors[#errors + 1] = { lnum = self.row_positions[issue.line] - 1, col = 0, message = issue.message, severity = vim.diagnostic.severity.ERROR }
    end
    vim.diagnostic.set(diagnostics, buffers.rows, errors, { virtual_text = true })
    if action ~= "write" then
      self:view("rows")
      if self.win then api.nvim_win_set_cursor(self.win, { self.row_positions[answer.issues[1].line], 0 }) end
    end
  elseif not answer.error and (action == "manifest" or action == "review") then
    self.raw_actions = answer.actions
    if action == "manifest" then
      replace(buffers.manifest, vim.split(answer.manifest, "\n", { plain = true }))
    else
      self.review_title = "Changes:"
      local diff = vim.text.diff(self.snapshot.manifest .. "\n", answer.manifest .. "\n",
        { result_type = "unified", ctxlen = 3 })
      local changes = vim.split(diff --[[@as string]], "\n", { plain = true, trimempty = true })
      for row, intent in vim.spairs(answer.actions or {}) do
        table.insert(changes, ("# %s: %s"):format(intent == "pin" and "Resolve version" or "Upgrade", row))
      end
      replace(buffers.review, #changes > 0 and changes or { "No pending changes" })
    end
    self:view(action)
  end
  vim.bo[buffers.rows].modifiable = self.snapshot ~= nil
  vim.bo[buffers.manifest].modifiable = true
  vim.bo[buffers.review].modifiable = false
  if self.notice then
    self.notice_tick = api.nvim_buf_get_changedtick(buffers[self.mode])
    local visible = self.win and api.nvim_win_get_tabpage(self.win) == api.nvim_get_current_tabpage()
    if not self.snapshot or not visible then
      effects.notify(self.nb.program.model.book.path .. " · " .. self.notice, answer.error and "error" or "info")
    end
  end
  if answer.error and not self.snapshot and self.win then api.nvim_win_close(self.win, true) end
  self:draw()
  if place and self.win then
    api.nvim_win_call(self.win, function() vim.fn.winrestview(place) end)
    self:select_row()
    self:draw_footer()
  end
end

--- Sync the active view. The S mapping returns immediately. Buffer writes
--- wait for the host so :wq closes the panel only after a successful sync.
---@param mode marimo.env.View
---@param wait boolean
function Panel:sync(mode, wait)
  if self.busy then
    if wait then error("MarimoEnv is waiting for the host", 0) end
    return
  end
  if self.mode ~= mode or not self.snapshot then
    if wait then error("Write from the active environment view", 0) end
    return
  end
  self.write_error = nil
  self:request("write")
  if not wait then return end
  local done = vim.wait(120000, function() return not self.busy or self.nb.program.stopped end, 15)
  if not done then error("Still waiting for the host to sync the environment", 0) end
  if self.nb.program.stopped then error("Notebook detached during sync", 0) end
  if self.write_error then error(self.write_error, 0) end
end

function Panel:reload()
  if self.busy then return end
  if (vim.bo[self.buffers.rows].modified or vim.bo[self.buffers.manifest].modified)
    and vim.fn.confirm("Discard environment edits and reload from the host?", "&Reload\n&Cancel", 2) ~= 1 then return end
  self:request("read")
end

function Panel:upgrade(first, last)
  if self.busy then return end
  local buf = self.buffers.rows
  local rows = api.nvim_buf_get_lines(buf, first-1, last, false)
  for i, row in ipairs(rows) do
    if not self.tree.branch_prefix_bytes[row] and tree.package_name(row) ~= "" then rows[i] = vim.startswith(row, "↑ ") and row:sub(#"↑ " + 1) or ("↑ " .. row) end
  end
  api.nvim_buf_set_lines(buf, first-1, last, false, rows)
end

function Panel:mount()
  local nb, buffers = self.nb, self.buffers
  for _, mode in ipairs({ "rows", "review", "manifest", "help" }) do
    local buf = api.nvim_create_buf(false, false)
    buffers[mode] = buf
    api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = function() self:dispose() end })
    local writable = mode ~= "help"
    vim.bo[buf].buftype, vim.bo[buf].bufhidden, vim.bo[buf].swapfile = writable and "acwrite" or "nofile", "hide", false
    api.nvim_buf_set_name(buf, nb.uri .. "/env/" .. mode)
    vim.bo[buf].filetype = ({ rows = "marimo-env", review = "diff", manifest = "toml", help = "marimo-env-help" })[mode]
    if writable then
      bind(buf, "S", function() self:sync(mode, false) end, "Sync environment")
      api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = function() self:sync(mode, true) end })
    else
      local add_line, finish = palette.writer(buf)
      palette.shortcuts(add_line, help)
      finish()
    end
    bind(buf, "R", function() self:reload() end, "Reload the host manifest")
    local function back()
      if self.mode == "help" then
        self:view(self.before_help)
      elseif self.mode == "manifest" then
        if self.busy then return end
        vim.bo[buf].modified = false
        self.notice = nil
        self:view("rows")
      else
        api.nvim_win_close(self.win, true)
      end
    end
    bind(buf, "q", back, mode == "manifest" and "Cancel manifest edits" or "Close environment")
    bind(buf, "<Esc>", back, "Leave this view")
    if mode == "rows" or mode == "review" then
      bind(buf, "M", function() self:request("manifest") end, "Edit raw manifest")
      bind(buf, "<Tab>", function()
        if self.busy then return end
        if self.mode == "review" then self:view("rows") else self:request("review") end
      end, "Toggle pending changes")
    end
    local function toggle_help()
      if self.busy then return end
      if self.mode == "help" then
        self:view(self.before_help)
        return
      end
      self.before_help = self.mode
      self:view("help")
    end
    bind(buf, "?", toggle_help, "Toggle help")
    bind(buf, "g?", toggle_help, "Toggle help")
    api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, { buffer = buf, callback = function()
      self:select_row()
      self:show_header()
      self:draw_footer()
    end })
    api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP", "InsertLeave" }, { buffer = buf, callback = function(event)
      if self.disposed or self.busy or self.mode ~= mode then return end
      if self.notice_tick and self.notice_tick ~= api.nvim_buf_get_changedtick(buf) then self.notice, self.notice_tick = nil, nil end
      if (event.event == "TextChanged" or event.event == "InsertLeave") and mode == "rows" and self.tree and vim.bo[buf].modifiable then
        self.tree:render(buf, true)
      end
      self:draw()
    end })
  end
  local rows = buffers.rows
  -- Open a new declaration beside the whole package, including its visible
  -- descendants. Return normal-mode keys so the new line is a native edit.
  for _, key in ipairs({ "o", "O" }) do
    vim.keymap.set("n", key, function()
      if not self.tree then return key end
      local at = vim.fn.line(".")
      local target, visible = at, lines(rows)
      if key == "o" then
        while self.tree.branch_prefix_bytes[visible[target + 1]] do target = target + 1 end
      else
        while target > 1 and self.tree.branch_prefix_bytes[visible[target]] do target = target - 1 end
      end
      if target == at then return key end
      return math.abs(target - at) .. (target > at and "j" or "k") .. key
    end, { buffer = rows, expr = true, desc = "marimo: Add a requirement" })
  end
  bind(rows, "U", function() self:upgrade(vim.fn.line("."), vim.fn.line(".")) end, "Toggle upgrade")
  api.nvim_buf_create_user_command(rows, "MarimoEnvUpgrade", function(args) self:upgrade(args.line1, args.line2) end, { range = true })
  bind(rows, "U", ":MarimoEnvUpgrade<CR>", "Toggle selected upgrades", "x")
  bind(rows, "<CR>", function()
    if self.busy or not self.tree then return end
    self.tree:move(rows, self.win, "toggle")
    self:draw()
  end, "Expand or collapse this package")
  for key, action in pairs({ h = "left", l = "right" }) do
    bind(rows, key, function()
      if self.tree and self.tree.branch_prefix_bytes[api.nvim_get_current_line()] and not self.busy then
        self.tree:move(rows, self.win, action)
        self:draw()
      else
        vim.cmd.normal({ args = { tostring(vim.v.count1) .. key }, bang = true })
      end
    end, "Navigate a package branch")
  end
end

--- Release the panel buffers when the notebook detaches or a buffer is wiped.
--- Keep modified requirements or manifest text in a listed draft buffer.
function Panel:dispose()
  if self.disposed then return end
  self.disposed = true
  local buffers = self.buffers
  vim.schedule(function()
    if self.win and api.nvim_win_is_valid(self.win) then api.nvim_win_close(self.win, true) end
    for mode, buf in pairs(buffers) do
      if api.nvim_buf_is_valid(buf) then
        if vim.bo[buf].modified and (mode == "rows" or mode == "manifest") then
          -- Keep unsaved text available to yank after its notebook is detached.
          local draft = api.nvim_create_buf(true, true)
          local content = lines(buf)
          if mode == "rows" and self.tree then content = self.tree:declarations(content) end
          api.nvim_buf_set_lines(draft, 0, -1, false, content)
          vim.bo[draft].filetype, vim.bo[draft].modifiable = vim.bo[buf].filetype, false
          api.nvim_buf_set_name(draft, "MarimoEnv draft " .. buf)
        end
        api.nvim_buf_delete(buf, { force = true })
      end
    end
    if self.nb.env == self and (not self.check_request or self.nb.program.stopped) then
      self.nb.env, self.nb.program.on_host_change = nil, nil
    end
  end)
end

local M = {}

--- Open the environment panel for this notebook, reusing any pending draft.
---@param nb marimo.ui.Notebook
function M.open(nb)
  local self = nb.env
  if self and self.disposed then
    if self.check_request then effects.notify("Waiting for the current environment request to finish") end
    return
  end
  if not self then
    self = setmetatable({ nb = nb, buffers = {}, mode = "rows" }, Panel)
    nb.env = self
    self:mount()
    nb.program.on_host_change = function()
      if nb.program.stopped then
        self:dispose()
        nb.env, nb.program.on_host_change = nil, nil
      elseif self.check_request then
        self.check_request()
      end
    end
  end
  if self.win and api.nvim_win_is_valid(self.win) then api.nvim_set_current_win(self.win); return end
  self.win = palette.open(self.buffers[self.mode], { resize = function() self:draw() end })
  api.nvim_win_set_cursor(self.win, { 1, 0 })
  local id = tostring(self.win)
  local scroll = api.nvim_create_autocmd("WinScrolled", { pattern = id, callback = function() self:draw_footer() end })
  api.nvim_create_autocmd("WinClosed", { pattern = id, once = true, callback = function()
    api.nvim_del_autocmd(scroll)
    self.win, self.footer = nil, nil
  end })
  self:view(self.mode)
  if self.mode == "rows" and not vim.bo[self.buffers.rows].modified and not self.sync_incomplete and not self.busy then self:request("read") end
end
return M
