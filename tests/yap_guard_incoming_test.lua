-- Approval navigation and refresh are owner-scoped; parked rows remain fully
-- visible and [a/ ]a operate on the board's own session.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")
local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })
local function park(buf, id, reason)
  state.running[buf] = {}
  state.pending_approvals[buf] = {
    id = id,
    tool = "bash",
    command = vim.json.encode({ command = "echo " .. id }),
    reason = reason,
    ts = os.date("%Y-%m-%dT%H:%M:%S"),
  }
end
park(a, "first", "park-a")
park(b, "second", "park-b")
guard.toggle(a)
local board_a = guard.buf(a)
local function row(board, reason)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if l:find(reason, 1, true) then
      return i
    end
  end
end
local first = assert(row(board_a, "park-a"))
assert(not row(board_a, "park-b"), "B approval leaked into A board")
assert(vim.fn.foldclosed(first) == -1, "parked approval should never fold")
vim.api.nvim_win_set_cursor(0, { first, 0 })
assert(vim.api.nvim_win_get_cursor(0)[1] == first, "cursor did not focus the own approval")
-- [a/ ]a remain bound on the board even when there is only one own row.
vim.api.nvim_feedkeys("]a", "mtx", false)
assert(vim.api.nvim_get_current_buf() == board_a, "]a escaped the owning board")
guard.toggle(a)

-- A second board has independent parked state and can be focused at once.
guard.toggle(b)
local board_b = guard.buf(b)
assert(board_b ~= board_a and row(board_b, "park-b"), "B board did not open independently")
assert(not row(board_b, "park-a"), "A approval leaked into B board")
vim.api.nvim_feedkeys("[a", "mtx", false)
assert(vim.api.nvim_get_current_buf() == board_b, "[a escaped the owning board")
guard.toggle(b)
state.pending_approvals[a] = nil
state.pending_approvals[b] = nil
state.running[a] = nil
state.running[b] = nil
print("OK guard incoming")
