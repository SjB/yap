local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1", description = "session A" })
local b = yap.new({ provider = "mock", model = "m1", description = "session B" })
state.running[a] = {}
guard.toggle(a)
local empty_lines = vim.api.nvim_buf_get_lines(guard.buf(a), 0, -1, false)
assert(#empty_lines == 5, "idle sessions should each have a root row")
local initial_cursor = vim.api.nvim_win_get_cursor(0)[1]
assert(
  empty_lines[3]:match("^▾ ") and empty_lines[4] == "" and empty_lines[5]:match("^▾ "),
  "idle roots missing expansion controls"
)
guard.toggle(a)

state.pending_approvals[a] = {
  id = "p1",
  tool = "bash",
  command = vim.json.encode({ command = "rm -rf /tmp/x" }),
  reason = "park-a",
  ts = os.date("%Y-%m-%dT%H:%M:%S"),
}
guard.record_result(a, { id = "h1", tool = "bash", command = '{"command":"echo old"}', reason = "hist-old" }, false)
guard.record_result(b, { id = "h3", tool = "write" }, nil)
-- An auto-approved decision is labelled distinctly in its folded summary.
guard.record_result(
  a,
  { id = "h0", tool = "bash", command = '{"command":"echo auto"}', reason = "hist-auto" },
  true,
  true
)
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
local park, newest, oldest = line_of("$ rm -rf /tmp/x"), line_of("hist-new"), line_of("hist-old")
assert(park and newest and oldest, "expected pending and history rows are missing")
assert(not line_of("No approvals for this session yet."), "empty state leaked into a populated board")
assert(park < newest and newest < oldest, "rows are not pending-first and latest-first")
assert(lines[newest - 1]:match("^%s+History$"), "history needs a heading nested under its root")
assert(vim.fn.foldclosed(newest - 1) == -1, "history heading should not fold")
assert(lines[3]:match("^▾ "), "session root missing from tree")
assert(lines[newest]:match("^%s+▾ "), "historical row does not start with open chevron")
assert(vim.fn.foldclosed(newest) == newest and vim.fn.foldclosed(oldest) == oldest, "history is not folded by entry")
assert(vim.fn.foldclosed(park) == -1, "pending row is folded")
assert(not lines[park]:match("%[%d+%-%d+%]"), "pending row has a redundant [id] chip")
local folded = vim.fn.foldtextresult(newest)
assert(folded:match("^▸ "), "foldtext does not use closed chevron: " .. folded)
assert(folded:find("Approved · bash · ", 1, true), "foldtext lacks outcome or tool: " .. folded)
assert(folded:find(" ago · hist-new", 1, true), "foldtext lacks age or reason: " .. folded)
assert(not folded:find("echo hist-one", 1, true), "foldtext should not show the raw command")
assert(vim.fn.foldtextresult(oldest):find("Denied · bash", 1, true), "denial is not labelled")
local auto_line = line_of("hist-auto")
assert(auto_line and newest < auto_line and auto_line < oldest, "auto-approved row is out of order")
assert(vim.fn.foldtextresult(auto_line):find("Auto-approved · bash", 1, true), "auto-approval is not labelled")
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

-- Another drawer projects the same global tree with its own native folds.
guard.toggle(b)
assert(guard.buf(b) ~= board, "second owner reused the first board buffer")
assert(th.lines(guard.buf(b)):find("$ rm -rf /tmp/x", 1, true), "global B drawer lacks A approval")
local timeout
for i, line in ipairs(vim.api.nvim_buf_get_lines(guard.buf(b), 0, -1, false)) do
  if line:find("timeout", 1, true) then
    timeout = i
  end
end
assert(timeout and vim.fn.foldtextresult(timeout):find("Timed out · write", 1, true), "timeout is not labelled")
assert(initial_cursor == 3, "without approvals initial toggle should focus first root")
print("OK guard layout")
