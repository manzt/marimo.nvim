-- User options and their defaults.

local M = {}

---@class marimo.Config
---@field host marimo.Config.Host
---@field live_edit boolean Send edits as they are made, not only on write or run.
---@field inline_images boolean Display images below their cells in terminals with Kitty graphics support. Defaults to true.
---@field language_servers table<string, marimo.Config.Server>|false What is particular to each Python language server, by the name of its config; false gives cells to none. A server not named here is used as it is.
---@field decisions table<string, string> Answers to choices a host poses when starting a runtime, by decision id.

---@class marimo.Config.Server
---@field python? fun(python: { prefix: string, executable?: string }): table The settings that tell the server which Python the notebook's kernel runs in. LSP has no word for it, so each server has its own.
---@field fileless? boolean Give the server the notebook under its `marimo://` name and not as its file. ruff says nothing under any address but the file's.

---@class marimo.Config.Host
---@field cmd string[]|fun(file: string): string[] Host launch command. A list gets the absolute notebook path appended. A function receives that path and returns the full argument list.
---@field startup_timeout_ms integer How long to wait for a newly started host to list the notebook in its catalog.

---@type marimo.Config
M.defaults = {
  host = {
    cmd = { "uvx", "marimo@latest", "edit", "--sandbox", "--headless" },
    startup_timeout_ms = 180000,
  },
  live_edit = true,
  inline_images = true,
  language_servers = {
    ty = {
      python = function(python) return { ty = { configuration = { environment = { python = python.prefix } } } } end,
      -- ty renames nothing in a file it does not count as part of the
      -- project: one git ignores, or one made since ty started. A document
      -- with no file it always counts.
      fileless = true,
    },
    pyrefly = {
      python = function(python) return { python = { pythonPath = python.executable or (python.prefix .. "/bin/python") } } end,
    },
  },
  decisions = {},
}

---@type marimo.Config
M.options = vim.deepcopy(M.defaults)

---@param opts? table
function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  local host = M.options.host
  vim.validate("host.cmd", host.cmd, { "table", "function" })
  vim.validate("host.startup_timeout_ms", host.startup_timeout_ms, "number")
  vim.validate("live_edit", M.options.live_edit, "boolean")
  vim.validate("inline_images", M.options.inline_images, "boolean")
  vim.validate("language_servers", M.options.language_servers, function(value) return value == false or type(value) == "table" end, "a table or false")
  vim.validate("decisions", M.options.decisions, "table")
end

--- The command that starts a host for `file`.
---@param file string
---@return string[]
function M.host_command(file)
  local cmd = M.options.host.cmd
  if type(cmd) == "function" then return cmd(file) end
  return vim.list_extend(vim.deepcopy(cmd), { file })
end

return M
