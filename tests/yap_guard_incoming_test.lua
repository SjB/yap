-- A newly arrived approval re-focuses the cursor (it needs a decision), while
-- a resolution or history refresh keeps the cursor where the user left it.
-- `]a`/`[a` cycle between parked approvals.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })

guard.record_result(a, {
  id = "h",
  tool = "bash",
  command = '{"command":"echo ha"}',
  reason = "hist-a",
}, false)

local function park(buf, id, reason, secs)
  state.running[buf] = {}
  state.pending_approvals[buf] = {
    id = id,
    tool = "bash",
    command = vim.json.encode({ command = "echo " .. id }),
    reason = reason,
    ts = os.date("%Y-%m-%dT%H:%M:%S", os.time() + secs),
  }
end

park(a, "first", "park-a", 1)
park(b, "second", "park-b", 2)
vim.api.nvim_set_current_buf(a)

guard.toggle()
local board = vim.api.nvim_get_current_buf()
assert(vim.fn.bufname(board) == "Yap Guard", "board did not open")

local function line_of(reason)
  for i, l in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if l:find(reason, 1, true) then
      return i
    end
  end
  return nil
end

local first = line_of("park-a")
local second = line_of("park-b")
local hist = line_of("hist-a")
assert(first and second and hist, "expected rows missing")

-- Both parked approvals are visible and the cursor is on the newest.
assert(vim.fn.foldclosed(first) == -1 and vim.fn.foldclosed(second) == -1, "parked approvals should be visible")
assert(vim.api.nvim_win_get_cursor(0)[1] == second, "cursor not on the newest approval")

-- `[a`/`]a` cycle between decisions.
vim.api.nvim_feedkeys("[a", "mtx", false)
assert(vim.api.nvim_win_get_cursor(0)[1] == first, "[a did not move to the older approval")
vim.api.nvim_feedkeys("]a", "mtx", false)
assert(vim.api.nvim_win_get_cursor(0)[1] == second, "]a did not move back to the newest approval")

-- Expand the history appendix and read a history row: a resolution keeps the
-- cursor there.
vim.api.nvim_win_set_cursor(0, { hist, 0 })
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false) -- open the appendix
vim.api.nvim_win_set_cursor(0, { line_of("hist-a"), 0 })
state.pending_approvals[b] = nil
guard.record_result(b, {
  id = "second",
  tool = "bash",
  command = '{"command":"echo second"}',
  reason = "resolved-b",
}, true)
guard.touch()
assert(vim.api.nvim_win_get_cursor(0)[1] == line_of("hist-a"), "resolution yanked the cursor off the history row")

-- A newly arrived approval re-takes focus.
park(b, "third", "park-c", 3)
guard.touch()
assert(vim.api.nvim_win_get_cursor(0)[1] == line_of("park-c"), "new approval did not re-focus the cursor")

guard.toggle() -- close
state.pending_approvals[a] = nil
state.pending_approvals[b] = nil
state.running[a] = nil
state.running[b] = nil
print("OK guard incoming")
