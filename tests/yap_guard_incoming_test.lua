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
local first = assert(row(board_a, "echo first"))
assert(row(board_a, "echo second"), "B approval missing from global board")
assert(vim.fn.foldclosed(first) == -1, "parked approval should never fold")
vim.api.nvim_win_set_cursor(0, { first, 0 })
assert(vim.api.nvim_win_get_cursor(0)[1] == first, "cursor did not focus the own approval")
-- Approval navigation crosses session boundaries without leaving the board.
vim.api.nvim_feedkeys("]a", "mtx", false)
assert(vim.api.nvim_get_current_buf() == board_a, "]a escaped the owning board")
assert(vim.api.nvim_win_get_cursor(0)[1] == row(board_a, "echo second"), "]a did not reach B approval")
vim.api.nvim_feedkeys("[a", "mtx", false)
assert(vim.api.nvim_win_get_cursor(0)[1] == first, "[a did not return to A approval")
park(b, "third", "incoming-b")
guard.touch(b)
assert(vim.api.nvim_win_get_cursor(0)[1] == row(board_a, "echo first"), "incoming approval moved selection")
assert(row(board_a, "echo third"), "incoming global approval not rendered")
guard.toggle(a)

-- A second board has independent parked state and can be focused at once.
guard.toggle(b)
local board_b = guard.buf(b)
assert(board_b ~= board_a and row(board_b, "echo third"), "B board did not open independently")
assert(row(board_b, "echo first"), "A approval missing from B projection")
vim.api.nvim_feedkeys("[a", "mtx", false)
assert(vim.api.nvim_get_current_buf() == board_b, "[a escaped the owning board")
guard.toggle(b)
state.pending_approvals[a] = nil
state.pending_approvals[b] = nil
state.running[a] = nil
state.running[b] = nil
print("OK guard incoming")
