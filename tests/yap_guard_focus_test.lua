-- A parked approval is the board's focus: the cursor lands on the newest one
-- and it is unfolded, while older approvals and the settled history stay
-- folded. The board aggregates every open session, so a parked approval in
-- another session appears too — the newest parked approval, whichever session
-- it belongs to, takes the focus.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })

-- One settled history row so the board has a non-approval entry to fold.
guard.record_result(a, {
  id = "h",
  tool = "bash",
  command = '{"command":"echo h"}',
  reason = "history-row",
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

-- Two parked approvals across two open sessions: the newer is the focus, the
-- older folds away with the history row.
local b = yap.new({ provider = "mock", model = "m1" })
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
assert(focus and other and hist, "expected rows missing")

-- The cursor is on the newest parked approval, which lives in another session.
local cur = vim.api.nvim_win_get_cursor(0)[1]
assert(cur == other, ("cursor not on the newest parked approval: %d vs %d"):format(cur, other))

-- That approval is unfolded; the older approval and history row are folded.
assert(vim.fn.foldclosed(other) == -1, "focus approval should be unfolded")
assert(vim.fn.foldclosed(focus) ~= -1, "older approval should be folded")
assert(vim.fn.foldclosed(hist) ~= -1, "history row should be folded")

-- Closed folds keep their normal styling; opening the section at the same
-- cursor position restores the active header and cursor line.
local ns = vim.api.nvim_get_namespaces()["yap.guard.active"]
assert(#vim.api.nvim_buf_get_extmarks(board, ns, 0, -1, {}) > 0, "open section lost its header highlight")
local header = vim.fn.foldclosed(hist)
vim.api.nvim_win_set_cursor(0, { header, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = board })
assert(not vim.wo.cursorline, "closed fold kept the cursor line highlight")
assert(#vim.api.nvim_buf_get_extmarks(board, ns, 0, -1, {}) == 0, "closed fold kept the header highlight")
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
assert(vim.wo.cursorline and vim.fn.foldclosed(header) == -1, "opening fold did not restore the cursor line")
assert(#vim.api.nvim_buf_get_extmarks(board, ns, 0, -1, {}) > 0, "opening fold did not restore the header highlight")

-- A refresh re-focuses the approval even if the cursor was moved away.
vim.api.nvim_win_set_cursor(0, { hist, 0 })
guard.touch()
assert(vim.api.nvim_win_get_cursor(0)[1] == other, "refresh did not re-focus the parked approval")

guard.toggle() -- close
state.pending_approvals[a] = nil
state.pending_approvals[b] = nil
state.running[a] = nil
state.running[b] = nil
print("OK guard focus")
