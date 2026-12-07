-- A parked approval is the board's focus: the cursor lands on the newest one
-- and the inbox (parked zone) is always fully visible. The history appendix
-- is the board's only fold, collapsed by default while an approval is parked.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })
local c = yap.new({ provider = "mock", model = "m1" })

-- Settled history in A and C, so the appendix has rows and grouping.
guard.record_result(a, {
  id = "h",
  tool = "bash",
  command = '{"command":"echo h"}',
  reason = "history-row",
}, false)
guard.record_result(c, {
  id = "hc",
  tool = "bash",
  command = '{"command":"echo c"}',
  reason = "history-c",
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

park(a, "older", "approval-a", 1)
park(b, "newer", "approval-b", 2)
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

local focus = line_of("approval-a")
local other = line_of("approval-b")
local hist = line_of("history-row")
local hist_c = line_of("history-c")
assert(focus and other and hist and hist_c, "expected rows missing")

-- The cursor is on the newest parked approval, which lives in another session.
local cur = vim.api.nvim_win_get_cursor(0)[1]
assert(cur == other, ("cursor not on the newest parked approval: %d vs %d"):format(cur, other))

-- The inbox is never folded; the history appendix is the board's only fold.
assert(vim.fn.foldclosed(focus) == -1, "parked approval should never fold")
assert(vim.fn.foldclosed(other) == -1, "parked approval should never fold")
assert(vim.fn.foldclosed(hist) ~= -1, "history appendix should be folded by default")
assert(vim.fn.foldclosed(hist_c) ~= -1, "history appendix should be folded by default")

-- cursorline (set by the drawer) marks the current row.
assert(vim.wo.cursorline, "cursor line is off")
vim.api.nvim_win_set_cursor(0, { hist, 0 })
assert(vim.wo.cursorline, "cursor line dropped while on the folded appendix")
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
assert(vim.fn.foldclosed(hist) == -1, "opening the appendix did not unfold it")
assert(vim.wo.cursorline, "opening the appendix dropped the cursor line")

guard.toggle() -- close
state.pending_approvals[a] = nil
state.pending_approvals[b] = nil
state.running[a] = nil
state.running[b] = nil
state.running[c] = nil
print("OK guard focus")
