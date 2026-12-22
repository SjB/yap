local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local fm = require("harness.model.frontmatter")
local state = require("harness.state")
local session = require("harness.session")

local waiting = yap.new()
local idle = yap.new()
fm.update(waiting, { description = "Waiting", turns = 3, updated_at = "2025-01-01T00:00:00Z" })
fm.update(idle, { description = "Idle", turns = 5, updated_at = "2025-01-02T00:00:00Z" })
state.awaiting[waiting] = true

local function capture()
  local captured
  vim.ui.select = function(items, opts)
    captured = { items = items, format = opts.format_item }
  end
  yap.sessions()
  local rows = {}
  for _, item in ipairs(captured.items) do
    local row = captured.format(item)
    assert(row:match("^" .. item.text .. "  %(.* ago%)$"), "archive label changed: " .. row)
    for _, badge in ipairs({ "turn", "running", "subagent" }) do
      assert(not row:find(badge, 1, true), "live badge leaked: " .. row)
    end
    rows[item.path] = row
  end
  assert(rows[vim.b[waiting].yap_path] and rows[vim.b[idle].yap_path], "session missing")
  return rows
end
local before = capture()
state.running[idle] = { started_at = vim.uv.now() - 5000 }
assert(vim.deep_equal(capture(), before), "running status changed archive labels")
state.running[idle] = nil
state.pending_approvals[idle] = {}
state.stopped[waiting] = true
assert(vim.deep_equal(capture(), before), "approval/stopped status changed archive labels")
state.pending_approvals[idle], state.stopped[waiting], state.awaiting[waiting] = nil, nil, nil

-- The wrapper forwards scope only; live UI callbacks belong outside history.
local original_pick = session.pick
local received
session.pick = function(opts, on_choice)
  received = opts
  assert(type(on_choice) == "function", "open callback missing")
end
yap.sessions("all")
session.pick = original_pick
assert(vim.deep_equal(received, { scope = "all" }), "sessions passed live callbacks: " .. vim.inspect(received))
print("OK picker archive labels")
