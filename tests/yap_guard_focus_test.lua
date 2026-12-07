-- A parked approval is the board's focus: the cursor lands on the newest one
-- and every parked section stays unfolded (a decision must never hide inside a
-- folded header). History-only sections fold by default; a closed fold keeps
-- its header tint and cursor line.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })
local c = yap.new({ provider = "mock", model = "m1" })

-- One settled history row in A (so a parked section carries history too) and
-- one history-only section C.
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

-- Two parked approvals across two sessions; a third session is history-only.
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

-- Every parked section is unfolded; a history-only section folds by default.
assert(vim.fn.foldclosed(other) == -1, "newest parked section should be unfolded")
assert(vim.fn.foldclosed(focus) == -1, "older parked section should stay unfolded")
assert(vim.fn.foldclosed(hist) == -1, "history in a parked section should stay unfolded")
assert(vim.fn.foldclosed(hist_c) ~= -1, "history-only section should be folded")

-- The active section's header identity is tinted warn; cursorline (set by the
-- drawer) marks the current row and stays on for closed folds too.
local ns = vim.api.nvim_get_namespaces()["yap.guard.active"]
assert(#vim.api.nvim_buf_get_extmarks(board, ns, 0, -1, {}) > 0, "open section lost its header highlight")
local header = vim.fn.foldclosed(hist_c)
vim.api.nvim_win_set_cursor(0, { header, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = board })
assert(vim.wo.cursorline, "closed fold dropped the cursor line")
assert(#vim.api.nvim_buf_get_extmarks(board, ns, 0, -1, {}) > 0, "closed fold lost its header label tint")
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
assert(vim.wo.cursorline and vim.fn.foldclosed(header) == -1, "opening fold did not restore the cursor line")
assert(#vim.api.nvim_buf_get_extmarks(board, ns, 0, -1, {}) > 0, "opening fold lost the header label tint")

guard.toggle() -- close
state.pending_approvals[a] = nil
state.pending_approvals[b] = nil
state.running[a] = nil
state.running[b] = nil
state.running[c] = nil
print("OK guard focus")
