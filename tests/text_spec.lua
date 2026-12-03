local t = require("helpers")
local text = require("marimo.lib.text")

return {
  ["edits to different lines merge"] = function()
    t.eq("A\nb\nC", text.merge("a\nb\nc", "A\nb\nc", "a\nb\nC"))
  end,

  ["the same edit on both sides is applied once"] = function()
    t.eq("a\nB\nc", text.merge("a\nb\nc", "a\nB\nc", "a\nB\nc"))
  end,

  ["edits to the same line conflict"] = function()
    t.eq(nil, text.merge("a\nb\nc", "a\nmine\nc", "a\ntheirs\nc"))
  end,

  ["different inserts at one position conflict"] = function()
    t.eq(nil, text.merge("a\nb", "a\nmine\nb", "a\ntheirs\nb"))
  end,

  ["a row follows its line across an insert above it"] = function()
    t.eq(3, text.translate(1, { "a", "b" }, { "new", "new", "a", "b" }))
  end,
}
