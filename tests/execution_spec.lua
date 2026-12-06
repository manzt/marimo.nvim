local t = require("helpers")
local execution = require("marimo.app.execution")

local function completed(outcome) return { state = { status = "completed", outcome = outcome } } end
local function text(value) return { mimetype = "text/plain", data = value } end

return {
  ["only a failed outcome makes the displayed execution a failure"] = function()
    local output = { media = text("42") }
    for _, record in ipairs({
      { state = { status = "running" } }, completed({ kind = "succeeded" }),
      completed({ kind = "cancelled" }), completed({ kind = "future-outcome" }),
    }) do
      t.eq({ parts = { { kind = "media", media = output.media } } }, execution.display(record, {}, output))
    end
    local skipped = completed({ kind = "skipped", reason = "upstream-failed", message = "Cell did not run" })
    t.eq({ parts = { { kind = "media", media = text("Cell did not run") } } }, execution.display(skipped, {}, nil))
    t.eq(nil, execution.outcome(completed({ kind = "skipped", reason = "superseded" })))

    local failure = { name = "ValueError", message = "bad value" }
    local failed = completed({ kind = "failed", error = failure })
    t.eq({ parts = { { kind = "error", name = "ValueError", media = text("ValueError: bad value") } }, failure = failure },
      execution.display(failed, {}, { media = nil }))
  end,

  ["stderr chunks can carry the same traceback as the outcome"] = function()
    local trace = "Traceback\nValueError: bad value"
    local failure = { name = "ValueError", message = "bad value", traceback = text(trace) }
    local record = completed({ kind = "failed", error = failure })
    local writes = {
      { seq = 3, content = { kind = "text", stream = "stderr", text = "bad value\n" } },
      { seq = 1, content = { kind = "text", stream = "stdout", text = trace } },
      { seq = 2, content = { kind = "text", stream = "stderr", text = "Traceback\nValueError: " } },
    }
    t.eq({ { kind = "media", media = text(trace) }, { kind = "error", media = text(trace), name = "ValueError" } },
      execution.display(record, writes, nil).parts)
  end,

  ["a traceback reported in console, outcome, and output is shown once in console order"] = function()
    local trace = { mimetype = "text/html", data = '<pre><span class="gr">ValueError</span>: bad value</pre>' }
    local record = completed({ kind = "failed", error = { name = "ValueError", message = "bad value", traceback = trace } })
    local console = {
      { seq = 1, content = { kind = "media", media = { mimetype = "application/vnd.marimo+traceback", data = trace.data } } },
      { seq = 2, content = { kind = "text", stream = "stdout", text = "after\n\n" } },
    }
    t.eq({ { kind = "error", name = "ValueError", media = trace }, { kind = "media", media = text("after\n\n") } },
      execution.display(record, console, { media = trace }).parts)
  end,
}
