-- Only this transport needs replacing when the host offers package operations.
local M = {}
local source
function M.code(payload)
  if not source then
    local path = assert(vim.api.nvim_get_runtime_file("lua/marimo/env/sandbox.py", false)[1], "Missing MarimoEnv adapter")
    source = table.concat(vim.fn.readfile(path), "\n")
  end
  local function encoded(text) return "b64decode('" .. vim.base64.encode(text) .. "').decode('utf-8')" end
  return table.concat({
    "from base64 import b64decode", "import json as _json", "_env = {}",
    "exec(" .. encoded(source) .. ", _env)",
    "_answer = await _env['respond'](" .. encoded(vim.json.encode(payload)) .. ")",
    "print('" .. require("marimo.app.env").marker .. "' + _json.dumps(_answer, separators=(',', ':')))",
  }, "\n")
end
return M
