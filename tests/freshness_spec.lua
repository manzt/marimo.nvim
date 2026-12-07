-- The example from the host protocol's "Variables and result freshness":
-- cell k7f2 reads `x`, which cell c3 binds.
local t = require("helpers")
local Model = require("marimo.app.model")
local freshness = require("marimo.app.freshness")

local function execution(id, cell, depends_on)
  return {
    id = id,
    cell_id = cell,
    runtime_id = "r1",
    code_fingerprint = "fp:" .. cell,
    created_at = id,
    state = { status = "completed", completed_at = id, outcome = { kind = "succeeded" }, depends_on = depends_on },
  }
end

local function records()
  local r = Model.records()
  r.runtime.r1 = { id = "r1", state = { status = "ready" } }
  r.cell.c3 = { id = "c3", code = "x = 21", code_fingerprint = "fp:c3", config = {} }
  r.cell.k7f2 = { id = "k7f2", code = "y = x * 2", code_fingerprint = "fp:k7f2", config = {} }
  r.execution.e12 = execution("e12", "c3", {})
  r.execution.e13 = execution("e13", "k7f2", { x = { execution_id = "e12", update = 0 } })
  r.variable.v1 = { id = "v1", execution_id = "e12", name = "x", revision = { execution_id = "e12", update = 0 } }
  return r
end

local function reasons(r)
  local index = freshness.index(r)
  return { c3 = index.c3.reason, k7f2 = index.k7f2.reason }
end

return {
  ["both results are current"] = function() t.eq({}, reasons(records())) end,

  ["an update to a value outdates its reader"] = function()
    local r = records()
    r.variable.v1.revision.update = 1
    t.eq({ k7f2 = "inputs changed" }, reasons(r))
  end,

  ["editing a cell outdates it and the cells that read from it"] = function()
    local r = records()
    r.cell.c3.code_fingerprint = "fp:edited"
    t.eq({ c3 = "source changed", k7f2 = "inputs changed" }, reasons(r))
  end,

  ["running the binder again outdates the reader"] = function()
    local r = records()
    r.execution.e12 = nil
    r.execution.e14 = execution("e14", "c3", {})
    r.variable.v1 = { id = "v1", execution_id = "e14", name = "x", revision = { execution_id = "e14", update = 0 } }
    t.eq({ k7f2 = "inputs changed" }, reasons(r))
  end,

  ["a name that was unbound and is now bound outdates the reader"] = function()
    local r = records()
    r.execution.e13.state.depends_on = { z = false }
    t.eq({}, reasons(r))
    r.variable.v2 = { id = "v2", execution_id = "e12", name = "z", revision = { execution_id = "e12", update = 0 } }
    t.eq({ k7f2 = "inputs changed" }, reasons(r))
  end,

  ["a result from an earlier runtime, and a cell never run"] = function()
    local r = records()
    r.execution.e12.runtime_id = "r0"
    r.execution.e13 = nil
    t.eq({ c3 = "previous runtime", k7f2 = "not run" }, reasons(r))
  end,

  ["a cell awaiting an execution belongs to its first queued run"] = function()
    local r = records()
    local origin = { kind = "cells", cell_ids = { "k7f2" } }
    r.run.first = { id = "first", created_at = "1", state = { status = "queued" }, origin = origin }
    r.run.next = { id = "next", created_at = "2", state = { status = "queued" }, origin = origin }
    local result = freshness.index(r).k7f2
    t.eq({ true, "queued", "first" }, { result.pending, result.state, result.pending_run_id })
    t.eq(nil, freshness.run_reason(result, "y = x * 3"))
    r.run.first.state = { status = "completed", outcome = { kind = "cancelled" } }
    t.eq("next", freshness.index(r).k7f2.pending_run_id)
  end,

  ["a running execution keeps its owner when the cell is queued again"] = function()
    local r = records()
    local active = execution("e14", "c3", {})
    active.run_id, active.state = "reactive", { status = "running" }
    local queued = execution("e15", "c3", {})
    queued.run_id, queued.state = "next", { status = "queued" }
    r.execution.e14, r.execution.e15 = active, queued
    r.run.later = { id = "later", state = { status = "queued" }, origin = { kind = "cells", cell_ids = { "c3" } } }
    local result = freshness.index(r).c3
    t.eq({ "running", "reactive" }, { result.state, result.pending_run_id })
    active.run_id = nil
    t.eq(nil, freshness.index(r).c3.pending_run_id, "work without a run cannot name a successor for cancellation")
    active.state = { status = "completed", outcome = { kind = "succeeded" } }
    t.eq("next", freshness.index(r).c3.pending_run_id)
  end,

  ["a cell with no result from this runtime waits for its first run, whatever is typed"] = function()
    local r = records()
    r.execution.e13 = nil
    r.cell.new = { id = "new", code = "", code_fingerprint = "fp:new", config = {} }
    local index = freshness.index(r)
    t.eq({ nil, "not run" }, { index.new.reason, index.k7f2.reason }, "an empty cell has nothing to run")
    t.eq("not run", freshness.run_reason(index.new, "z = 1"), "typed here, before the host has it")
    t.eq("not run", freshness.run_reason(index.k7f2, "y = x * 3"))
    t.eq(nil, freshness.run_reason(index.k7f2, "  "))
    t.eq("edited", freshness.run_reason(index.c3, "x = 22"), "a cell with a result is edited")
  end,

  ["an interrupted run, and a blank cell left over from an earlier runtime"] = function()
    local r = records()
    r.execution.e13.state.outcome = { kind = "cancelled" }
    r.execution.e12.runtime_id = "r0"
    r.cell.c3.code = ""
    local index = freshness.index(r)
    t.eq({ nil, "interrupted" }, { index.c3.reason, index.k7f2.reason })
  end,
}
