-- Run every tests/*_spec.lua:   nvim -l tests/run.lua
--
-- A spec returns a table of named functions. A function passes if it returns
-- without error.

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2))))
vim.opt.runtimepath:prepend(root)
package.path = root .. "/tests/?.lua;" .. package.path

local failed, passed = 0, 0
local specs = vim.fn.glob(root .. "/tests/*_spec.lua", false, true)
table.sort(specs)
for _, path in ipairs(specs) do
  local cases = dofile(path)
  local names = vim.tbl_keys(cases)
  table.sort(names)
  for _, name in ipairs(names) do
    local ok, err = xpcall(cases[name], debug.traceback)
    if ok then
      passed = passed + 1
    else
      failed = failed + 1
      io.write(("FAIL %s: %s\n%s\n\n"):format(vim.fs.basename(path), name, err))
    end
  end
end
io.write(("%d passed, %d failed\n"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
