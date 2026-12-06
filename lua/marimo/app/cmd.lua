-- Every side effect the notebook loop can ask for.
--
-- `update` returns commands; `effects.lua` carries them out. A command that
-- has an answer says which message to build from it.

local M = {}

---@class marimo.Cmd.Connect Follow the notebook's event stream until detached.
---@field type "connect"

---@class marimo.Cmd.Disconnect Stop following the event stream.
---@field type "disconnect"

---@class marimo.Cmd.Request Call a host operation.
---@field type "request"
---@field op string
---@field body? table
---@field headers? table<string, string>
---@field params? table<string, string> Path parameters beyond the notebook id.
---@field timeout_ms? integer
---@field reply fun(result: marimo.Result): marimo.Msg Builds the message to send back.

---@class marimo.Cmd.Notify
---@field type "notify"
---@field text string
---@field level "info"|"warn"|"error"

---@class marimo.Cmd.Progress
---@field type "progress"
---@field status "running"|"success"|"failed"|"cancel"
---@field text string

---@class marimo.Cmd.Show Open a scratch window with some text.
---@field type "show"
---@field title string
---@field text string

---@class marimo.Cmd.List Fill the location list with cells.
---@field type "list"
---@field title string
---@field items { id: string, text: string }[]

---@class marimo.Cmd.Choose Ask the user to pick an option for a host decision.
---@field type "choose"
---@field prompt string
---@field options { id: string, label: string }[]
---@field reply fun(option: string?): marimo.Msg

---@class marimo.Cmd.Select Move the selection, or the open editor, to a cell.
---@field type "select"
---@field id string
---@field from? string Only if the user is still on this cell.

---@class marimo.Cmd.Detach Close the notebook and stop this loop.
---@field type "detach"

---@class marimo.Cmd.Locate Look for a path on this machine.
---@field type "locate"
---@field path string
---@field reply fun(hostname: string, exists: boolean): marimo.Msg Builds the message to send back, from this machine's name and whether the path is here.

---@alias marimo.Cmd
---| marimo.Cmd.Connect
---| marimo.Cmd.Disconnect
---| marimo.Cmd.Request
---| marimo.Cmd.Notify
---| marimo.Cmd.Progress
---| marimo.Cmd.Show
---| marimo.Cmd.List
---| marimo.Cmd.Choose
---| marimo.Cmd.Select
---| marimo.Cmd.Detach
---| marimo.Cmd.Locate

---@return marimo.Cmd.Connect
function M.connect() return { type = "connect" } end

---@return marimo.Cmd.Disconnect
function M.disconnect() return { type = "disconnect" } end

---@param op string
---@param reply fun(result: marimo.Result): marimo.Msg
---@param opts? { body?: table, headers?: table<string, string>, params?: table<string, string>, timeout_ms?: integer }
---@return marimo.Cmd.Request
function M.request(op, reply, opts)
  opts = opts or {}
  return {
    type = "request",
    op = op,
    reply = reply,
    body = opts.body,
    headers = opts.headers,
    params = opts.params,
    timeout_ms = opts.timeout_ms,
  }
end

---@param text string
---@param level? "info"|"warn"|"error"
---@return marimo.Cmd.Notify
function M.notify(text, level) return { type = "notify", text = text, level = level or "info" } end

---@param status "running"|"success"|"failed"|"cancel"
---@param text string
---@return marimo.Cmd.Progress
function M.progress(status, text) return { type = "progress", status = status, text = text } end

---@param title string
---@param text string
---@return marimo.Cmd.Show
function M.show(title, text) return { type = "show", title = title, text = text } end

---@param title string
---@param items { id: string, text: string }[]
---@return marimo.Cmd.List
function M.list(title, items) return { type = "list", title = title, items = items } end

---@param prompt string
---@param options { id: string, label: string }[]
---@param reply fun(option: string?): marimo.Msg
---@return marimo.Cmd.Choose
function M.choose(prompt, options, reply)
  return { type = "choose", prompt = prompt, options = options, reply = reply }
end

---@param id string
---@param from? string
---@return marimo.Cmd.Select
function M.select(id, from) return { type = "select", id = id, from = from } end

---@return marimo.Cmd.Detach
function M.detach() return { type = "detach" } end

---@param path string
---@param reply fun(hostname: string, exists: boolean): marimo.Msg
---@return marimo.Cmd.Locate
function M.locate(path, reply) return { type = "locate", path = path, reply = reply } end

return M
