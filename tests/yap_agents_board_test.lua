local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local agents = require("harness.ui.agents")
local state = require("harness.state")
assert(vim.fn.exists(":YapAgents") == 2)
local parent = yap.new()
local function child(task, owner, amount)
  local buf = yap.new({ hidden = true })
  vim.b[buf].yap_subagent_parent = owner
  vim.b[buf].yap_subagent_task = task
  vim.b[buf].yap_subagent_started = vim.uv.now() - 3000
  if amount then
    vim.b[buf].yap_session_usage = { cost = amount }
  end
  return buf
end
vim.b[parent].yap_session_usage = { cost = 0.1 }
state.live_usage[parent] = { cost = 0.02 }
local children = {}
for i = 1, 5 do
  children[i] = child("Task " .. i, parent, i == 5 and nil or 0.01)
end
-- Explicitly remove the fifth price: absence differs from known zero.
vim.b[children[5]].yap_session_usage = {}
local nested = child("Nested", children[1], 0.03)
state.live_usage[children[1]] = { cost = 0.005 }
state.running[children[1]] = {}
state.pending_approvals[children[2]] = {}
state.running[children[2]] = {}
vim.b[children[3]].yap_subagent_outcome = "complete"
vim.b[children[3]].yap_subagent_finished = vim.uv.now()
local snapshot = agents.snapshot(parent)
assert(#snapshot.rows == 6, "nested/completed child missing")
assert(math.abs(snapshot.cost - 0.195) < 1e-8, "double-counted live/saved/tree cost: " .. snapshot.cost)
assert(snapshot.unknown == 1, "unknown price must not become zero")
yap.agents(parent)
local board = agents.buf(parent)
local win = vim.api.nvim_get_current_win()
assert(board == vim.api.nvim_get_current_buf())
local content = th.lines(board)
assert(content:find("approval", 1, true) and content:find("complete", 1, true))
assert(content:find("unknown (1 sessions)", 1, true))
assert(content:find("Task 5", 1, true) and content:find("Nested", 1, true))
local function select_row(needle)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(needle, 1, true) then
      vim.api.nvim_win_set_cursor(win, { i, 0 })
      return
    end
  end
  error("row not found: " .. needle)
end
local stopped
local original_stop = yap.stop
yap.stop = function(buf)
  stopped = buf
  state.running[buf].stop_requested = true
end
select_row("Task 1")
vim.api.nvim_feedkeys("x", "mtx", false)
assert(stopped == children[1] and state.running[children[2]], "must stop only selected child")
assert(th.lines(board):find("stopping", 1, true))
-- New result lines above the selection must not retarget a later cancellation.
select_row("Task 5")
vim.api.nvim_buf_set_lines(children[3], -1, -1, false, { "# @assistant", "Found the regression." })
agents.touch(parent)
assert(vim.api.nvim_get_current_line():find("Task 5", 1, true), "refresh changed selected agent")
assert(th.lines(board):find("Result: Found the regression.", 1, true), "missing result preview")
yap.stop = original_stop
vim.b[children[3]].yap_subagent_task = "Finished updated"
th.wait_until(function()
  return th.lines(board):find("Finished updated", 1, true)
end, "visible board did not refresh", 2000)
select_row("Finished updated")
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "mtx", false)
assert(vim.api.nvim_get_current_buf() == children[3], "Enter must inspect selected transcript")
vim.api.nvim_set_current_win(win)
vim.api.nvim_feedkeys("q", "mtx", false)
assert(#vim.fn.win_findbuf(board) == 0 and state.running[children[2]], "closing must not cancel work")
agents.toggle(parent)
assert(#vim.fn.win_findbuf(board) == 1)
-- Wiping an owner disposes the board and timer.
state.running[children[1]], state.running[children[2]] = nil, nil
vim.api.nvim_buf_delete(parent, { force = true })
assert(not vim.api.nvim_buf_is_valid(board), "owner cleanup leaked board")
print("OK agents board: tree costs, statuses, refresh, inspect, targeted stop and cleanup")
