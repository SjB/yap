local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
vim.api.nvim_set_hl(0, "Comment", { fg = "#617283", italic = true, bold = true })
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")
vim.o.laststatus = 2

local a = yap.new({ provider = "mock", model = "m1", description = "session A" })
local b = yap.new({ provider = "mock", model = "m1", description = "session B" })
state.running[a] = {}
guard.toggle(a)
local empty_lines = vim.api.nvim_buf_get_lines(guard.buf(a), 0, -1, false)
assert(#empty_lines == 2, "idle sessions should each have a root row")
assert(
  not table.concat(empty_lines):find("▾", 1, true) and not table.concat(empty_lines):find("▸", 1, true),
  "non-expandable roots must not have chevrons"
)
assert(vim.api.nvim_win_get_cursor(0)[1] == 1, "without approvals initial toggle should focus first root")
guard.toggle(a)

state.pending_approvals[a] = {
  id = "p1",
  tool = "bash",
  command = '{"command":"rm -rf /tmp/x"}',
  reason = "park-a",
}
guard.record_result(a, { tool = "bash", command = '{"command":"echo old"}', reason = "hist-old" }, false)
guard.record_result(b, { tool = "write", command = '{"path":"/tmp/timeout-target"}', reason = "hist-timeout" }, nil)
guard.record_result(a, { tool = "bash", command = '{"command":"echo auto"}', reason = "hist-auto" }, true, true)
local raw = "printf 'first\\nsecond'\n  echo hist-one && echo hist-two\ncat <<'EOF'\nfull payload\nEOF"
local call = { id = "history-call", occurrence = 2 }
state.last_tool_call[a] = call
guard.record_result(a, { tool = "bash", command = vim.json.encode({ command = raw }), reason = "hist-new" }, true)
-- Inspect must retain the recorded call, not the latest tool in this session.
state.last_tool_call[a] = { id = "later-call", occurrence = 1 }
vim.api.nvim_set_current_buf(a)
guard.toggle(a)
local board = guard.buf(a)
local win = vim.api.nvim_get_current_win()
local function lines()
  return vim.api.nvim_buf_get_lines(board, 0, -1, false)
end
local function row(text)
  for i, line in ipairs(lines()) do
    if line:find(text, 1, true) then
      return i, line
    end
  end
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function select(text)
  vim.api.nvim_win_set_cursor(win, { assert(row(text), "missing row: " .. text), 0 })
end
assert(row("Recent approvals · 3") and row("Recent approvals · 1"), "history headings have wrong counts")
assert(
  not row("Allowed  bash printf") and not row("Auto-allowed") and not row("Denied") and not row("Timed out"),
  "history must start hidden"
)
select("Recent approvals · 3")
key("<CR>")
select("Recent approvals · 1")
key("<Tab>")
local park, newest, auto, oldest =
  row("$ rm -rf /tmp/x"), row("Allowed  bash printf"), row("Auto-allowed  bash echo auto"), row("Denied  bash echo old")
assert(lines()[park]:match("%$ rm %-rf /tmp/x · park%-a$"), "unknown reason must remain intact beside its command")
assert(park and newest and auto and oldest, "expected pending and history rows are missing")
assert(park < newest and newest < auto and auto < oldest, "rows are not pending-first and latest-first")
assert(lines()[newest - 1]:match("└─ Recent approvals · 3$"), "history needs its nested Recent approvals heading")
local heading_indent = #lines()[newest - 1]:match("^%s*")
local entry_indent = #lines()[newest]:match("^%s*")
assert(entry_indent == heading_indent + 5, "settled approval needs an extra indentation level")
local pending_indent = #lines()[park]:match("^%s*")
assert(pending_indent == 0 and park == 1, "pending approval must share its root session row")
local status_width = vim.fn.strdisplaywidth(yap.config.icons.approval)
assert(heading_indent == 0, "history rail must start at column zero")
assert(entry_indent == 5, "settled entries must nest beneath the history rail")

assert(row("Timed out  write /tmp/timeout-target"), "timeout outcome/target missing")
assert(not lines()[1]:find("▾", 1, true), "root must not show disclosure arrow")
assert(lines()[park]:match("%[%d+%-%d+%]"), "root row lacks bracketed session ID")
local collapsed = raw:gsub("%s+", " ")
assert(
  vim.trim(lines()[newest]) == "Allowed  bash " .. collapsed,
  "history did not show the full collapsed raw command"
)
assert(auto == newest + 1 and oldest == auto + 1, "history must use exactly one ordinary line per entry")
assert(#lines() == 8, "collapsed pending reason/history emitted unexpected detail lines")
for _, forbidden in ipairs({ "hist-new", "hist-auto", "hist-old", "hist-timeout", "ago", "Approved" }) do
  assert(not th.lines(board):find(forbidden, 1, true), "history exposes reason/age/old label: " .. forbidden)
end
local function history_style(fg)
  local hl = vim.api.nvim_get_hl(0, { name = "YapGuardHistory", link = false })
  assert(hl.fg == fg, "history must use Comment foreground")
  assert(not hl.italic and not hl.bold, "history must suppress Comment italics and bold")
  assert(
    not vim.api.nvim_get_hl(0, { name = "YapGuardHistory", link = true }).link,
    "history must not link to italic Comment"
  )
  local active = vim.api.nvim_get_hl(0, { name = "YapGuardVisible", link = false })
  assert(active.underline and not active.bold and not active.fg, "visible descriptions must only add underline")
  local ns = assert(vim.api.nvim_get_namespaces()["yap.guard.hl"])
  for _, line in ipairs({ newest - 1, newest, auto, oldest }) do
    local marks = vim.api.nvim_buf_get_extmarks(board, ns, { line - 1, 0 }, { line - 1, -1 }, { details = true })
    assert(#marks > 0, "history row lacks highlight")
    for _, mark in ipairs(marks) do
      assert(mark[4].hl_group == "YapGuardHistory", "history row uses active/italic highlighting")
    end
  end
  local active_title = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(board, ns, { 0, 0 }, { 0, -1 }, { details = true })) do
    active_title = active_title or mark[4].hl_group == "YapGuardVisible"
  end
  assert(active_title, "active title lost its distinct highlight")
end
history_style(0x617283)
vim.api.nvim_set_hl(0, "Comment", { fg = "#8293a4", italic = true, bold = true })
vim.api.nvim_exec_autocmds("ColorScheme", { pattern = "guard-test" })
guard.touch(a)
history_style(0x8293a4)
local function no_folds(target_win)
  vim.api.nvim_win_call(target_win, function()
    assert(not vim.wo.foldenable, "Guard enabled fold backgrounds")
    for i = 1, vim.api.nvim_buf_line_count(board) do
      assert(vim.fn.foldlevel(i) == 0 and vim.fn.foldclosed(i) == -1, "Guard contains a native history fold")
    end
  end)
end
no_folds(win)
select("Allowed  bash printf")
local before = lines()
key("<Tab>")
key("za")
assert(vim.deep_equal(lines(), before), "history Tab/za must be a no-op")
assert(
  lines()[vim.api.nvim_win_get_cursor(win)[1]]:find("Recent approvals", 1, true),
  "history Tab must return to heading"
)
select("Allowed  bash printf")
key("Y")
assert(vim.fn.getreg('"') == raw, "history copy lost raw multiline payload")
assert(vim.fn.getreg("+") == raw, "history clipboard lost raw multiline payload")
local original_reveal = yap.reveal_call
local inspected = {}
yap.reveal_call = function(path, target)
  inspected[#inspected + 1] = { path = path, call = target }
end
key("<CR>")
key("i")
assert(#inspected == 2, "Enter/i must both inspect history")
for _, target in ipairs(inspected) do
  assert(target.path == vim.b[a].yap_path and vim.deep_equal(target.call, call), "history inspected wrong call/session")
end
yap.reveal_call = original_reveal
assert(vim.api.nvim_get_current_win() == win, "history action stole Guard focus")
assert(vim.deep_equal(lines(), before), "inspect expanded history")
guard.touch(a)
assert(vim.api.nvim_win_get_cursor(win)[1] == row("Allowed  bash printf"), "refresh lost history selection")
no_folds(win)

-- Root collapse without a pending approval hides its history across refresh/reopen.
local pending_request = state.pending_approvals[a]
state.pending_approvals[a] = nil
guard.touch(a)
vim.api.nvim_win_set_cursor(win, { 1, 0 })
key("<Tab>")
assert(not row("Allowed  bash printf") and not row("$ rm -rf /tmp/x"), "root collapse kept approval rows")
guard.touch(a)
assert(not row("Allowed  bash printf"), "refresh expanded collapsed root")
guard.toggle(a)
guard.toggle(a)
win = vim.api.nvim_get_current_win()
assert(not row("Allowed  bash printf"), "reopen forgot root collapse")
vim.api.nvim_win_set_cursor(win, { 1, 0 })
key("<Tab>")
state.pending_approvals[a] = pending_request
guard.touch(a)
assert(vim.deep_equal(lines(), before), "reexpand changed flat history")
no_folds(win)

-- Another owner projects all history without inheriting A's collapsed subtree.
guard.toggle(b) -- close the visible A projection, regardless of invoking owner
guard.toggle(b) -- open B
assert(guard.buf(b) ~= board, "second owner reused first board buffer")
local b_board = guard.buf(b)
local global = th.lines(b_board)
assert(
  not global:find("Allowed  bash printf", 1, true) and not global:find("Timed out", 1, true),
  "B inherited A's history expansion"
)
for _, count in ipairs({ 3, 1 }) do
  local found = false
  for i, line in ipairs(vim.api.nvim_buf_get_lines(b_board, 0, -1, false)) do
    if line:find("Recent approvals · " .. count, 1, true) then
      vim.api.nvim_win_set_cursor(0, { i, 0 })
      key("<Tab>")
      found = true
      break
    end
  end
  assert(found, "B missing history heading/count " .. count)
end
global = th.lines(b_board)
assert(
  global:find("Allowed  bash printf", 1, true) and global:find("Timed out  write /tmp/timeout-target", 1, true),
  "B drawer lacks global history"
)
assert(not vim.wo.foldenable, "second drawer enabled history folds")
state.running[a] = nil
local winbar =
  vim.api.nvim_eval_statusline(vim.wo.winbar, { winid = vim.api.nvim_get_current_win(), use_winbar = true }).str
assert(not winbar:find("History", 1, true), "winbar repeats history count")
print("OK guard layout")
