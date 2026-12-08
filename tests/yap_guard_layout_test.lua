-- The guard board is session-owned: pending approvals first, then a flat
-- latest-first history. Historical rows are individually folded and leave the pending row
-- with its [id] chip; their complete command is in the two-space-indented body.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1", description = "session A" })
local b = yap.new({ provider = "mock", model = "m1", description = "session B" })
state.running[a] = {}
state.pending_approvals[a] = {
  id = "p1",
  tool = "bash",
  command = vim.json.encode({ command = "rm -rf /tmp/x" }),
  reason = "park-a",
  ts = os.date("%Y-%m-%dT%H:%M:%S"),
}
guard.record_result(a, { id = "h1", tool = "bash", command = '{"command":"echo old"}', reason = "hist-old" }, true)
guard.record_result(
  a,
  { id = "h2", tool = "bash", command = '{"command":"echo hist-one && echo hist-two"}', reason = "hist-new" },
  true
)

vim.api.nvim_set_current_buf(a)
guard.toggle(a)
local board = guard.buf(a)
assert(board and vim.api.nvim_buf_is_valid(board), "guard.buf(owner) did not return A's board")
assert(board ~= guard.buf(b), "board buffers are not unique per session")
assert(vim.api.nvim_get_current_buf() == board, "guard did not open the owning board")

local lines = vim.api.nvim_buf_get_lines(board, 0, -1, false)
local function line_of(text)
  for i, line in ipairs(lines) do
    if line:find(text, 1, true) then
      return i
    end
  end
end
local park, newest, oldest = line_of("park-a"), line_of("hist-new"), line_of("hist-old")
assert(park and newest and oldest, "expected pending and history rows are missing")
assert(park < newest and newest < oldest, "rows are not pending-first and latest-first")
assert(not table.concat(lines, "\n"):find("History", 1, true), "history header leaked into flat board")
assert(not table.concat(lines, "\n"):find("session A", 1, true), "session group leaked into flat board")
assert(lines[newest]:match("^▾ "), "historical row does not start with open chevron")
assert(vim.fn.foldclosed(newest) == newest and vim.fn.foldclosed(oldest) == oldest, "history is not folded by entry")
assert(vim.fn.foldclosed(park) == -1, "pending row is folded")
assert(lines[park]:match("%[%d+%-%d+%]"), "pending row lost its [id] chip")
local folded = vim.fn.foldtextresult(newest)
assert(folded:match("^▸ "), "foldtext does not use closed chevron: " .. folded)
assert(lines[line_of("echo hist-one")]:match("^  "), "historical command body is not indented")
assert(lines[line_of("&& echo hist-two")]:match("^  "), "wrapped command body is not indented")

-- Open a row, refresh, and close/reopen: its fold state must survive both.
vim.api.nvim_win_set_cursor(0, { newest, 0 })
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
assert(vim.fn.foldclosed(newest) == -1, "historical row did not open")
assert(vim.fn.foldclosed(oldest) == oldest, "opening one call opened another")
guard.touch(a)
assert(vim.fn.foldclosed(newest) == -1, "refresh lost historical fold state")
guard.toggle(a)
guard.toggle(a)
board = guard.buf(a)
local reopened = line_of("hist-new")
assert(vim.fn.foldclosed(reopened) == -1, "reopen lost historical fold state")

-- The other owner remains isolated and can be opened simultaneously.
guard.toggle(b)
assert(guard.buf(b) ~= board, "second owner reused the first board buffer")
assert(not th.lines(guard.buf(b)):find("park-a", 1, true), "A approval leaked into B board")
print("OK guard layout")
