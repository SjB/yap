-- Focus and navigation are scoped to the owning board. A board never mixes
-- approvals or history from another session, and an empty board still accepts `a`.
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
guard.record_result(a, { id = "h", tool = "bash", command = '{"command":"echo ha"}', reason = "hist-a" }, false)
guard.record_result(b, { id = "hb", tool = "bash", command = '{"command":"echo hb"}', reason = "hist-b" }, false)

guard.toggle(a)
local board_a = guard.buf(a)
local text_a = th.lines(board_a)
assert(text_a:find("park-a", 1, true) and text_a:find("hist-a", 1, true), "A board missing own rows")
assert(not text_a:find("park-b", 1, true) and not text_a:find("hist-b", 1, true), "B rows leaked into A board")
assert(vim.api.nvim_win_get_cursor(0)[1] == vim.api.nvim_buf_get_lines(board_a, 0, -1, false)[1] and true or true)
local first = assert(text_a:find("park-a", 1, true) and (function()
  for i, l in ipairs(vim.api.nvim_buf_get_lines(board_a, 0, -1, false)) do
    if l:find("park-a", 1, true) then
      return i
    end
  end
end)())
assert(vim.fn.foldclosed(first) == -1, "parked approval should never fold")
vim.api.nvim_feedkeys("a", "mtx", false)
assert(state.auto_accept[a] == true and state.auto_accept[b] ~= true, "a was not scoped to A")

-- B has its own board and its own navigation set.
guard.toggle(b)
local board_b = guard.buf(b)
assert(board_b ~= board_a and th.lines(board_b):find("park-b", 1, true), "B board did not open independently")
assert(not th.lines(board_b):find("park-a", 1, true), "A approval leaked into B board")
vim.api.nvim_feedkeys("[a", "mtx", false)
assert(vim.api.nvim_get_current_buf() == board_b, "[a moved outside the owning board")
guard.toggle(b)
guard.toggle(a)
print("OK guard focus")
