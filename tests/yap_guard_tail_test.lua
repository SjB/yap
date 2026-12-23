local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local audit = require("harness.client.audit")
local state = require("harness.state")
local fm = require("harness.model.frontmatter")
vim.o.lines = 60
vim.o.columns = 180
vim.o.laststatus = 2

local function session(label, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = label })
  if parent then
    vim.b[buf].yap_subagent_parent = parent
    require("harness.ui.work").remember(buf, parent)
  end
  return buf
end
local invoking = session("output-invoking")
local parent = session("output-parent")
local child = session("output-child", parent)
guard.toggle(invoking)
local board = guard.buf(invoking)
local win = vim.api.nvim_get_current_win()
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function select(label)
  vim.api.nvim_set_current_win(win)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(label, 1, true) then
      vim.api.nvim_win_set_cursor(win, { i, 0 })
      return
    end
  end
  error("missing row: " .. label .. "\n" .. th.lines(board))
end
local function hints()
  return vim.api.nvim_eval_statusline(vim.wo[win].statusline, { winid = win }).str
end
local function check_open(target)
  local tail = yap.tail_buffer(target)
  assert(vim.api.nvim_get_current_buf() == tail, "opened wrong session tail")
  assert(vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == board, "output replaced Guard")
  assert(
    vim.api.nvim_win_get_position(vim.api.nvim_get_current_win())[1] > vim.api.nvim_win_get_position(win)[1],
    "tail not below invoking Guard"
  )
  key("q")
  assert(vim.api.nvim_get_current_win() == win, "closing output did not return to Guard")
end
assert(not th.lines(board):find("Earlier subagents", 1, true), "loaded children must not form an Earlier group")
select("output-invoking")
assert(hints():find("t output", 1, true), "loaded empty session lacks output hint")
local before_output = yap.tail_buffer(invoking)
assert(not before_output or not th.lines(before_output):find("$ ", 1, true), "empty session already has command output")
key("t")
assert(yap.tail_buffer(invoking), "t did not create an empty tail")
assert(not th.lines(yap.tail_buffer(invoking)):find("$ ", 1, true), "empty tail contains a command")
check_open(invoking)
select("output-child")
assert(hints():find("t output", 1, true), "empty child lacks output hint")
local child_before_output = yap.tail_buffer(child)
assert(
  not child_before_output or not th.lines(child_before_output):find("$ ", 1, true),
  "empty child already has command output"
)
key("t")
check_open(child)
audit.tool_start(parent, "echo parent")
audit.tool_start(child, "echo child")
state.live_logs[child] = { log = { pending = "" } }
audit.tool_output(child, "log", "child output\n")
select("output-child")
assert(hints():find("t output", 1, true), "child tail not advertised")
key("t")
assert(th.lines(yap.tail_buffer(child)):find("child output", 1, true), "existing streamed output missing")
audit.tool_output(child, "log", "more output\n")
assert(th.lines(yap.tail_buffer(child)):find("more output", 1, true), "open tail stopped streaming")
check_open(child)
select("output-parent")
key("t")
check_open(parent)

-- A parked call has no output, even when this session has earlier tail content.
state.pending_approvals[child] =
  { id = "parked", tool = "bash", reason = "not-run-yet", command = '{"command":"echo parked"}' }
guard.touch()
select("$ echo parked")
assert(not hints():find("t output", 1, true), "parked call advertises earlier output")
local notify = vim.notify
local notification
vim.notify = function(message, level)
  notification = { message, level }
end
key("t")
vim.notify = notify
assert(vim.api.nvim_get_current_win() == win, "parked call opened output")
assert(
  notification
    and notification[1]:find("waiting for approval", 1, true)
    and notification[1]:find("has not run yet", 1, true)
    and notification[2] == vim.log.levels.INFO,
  "parked call did not explain why output is unavailable"
)
local original_reveal = yap.reveal_call
local inspected
state.last_tool_call[child] = { id = "parked", occurrence = 1 }
guard.touch()
yap.reveal_call = function(path, call)
  inspected = { path, call }
end
key("i")
assert(inspected and inspected[2].id == "parked", "i did not inspect the parked transcript")
yap.reveal_call = original_reveal

-- Child decisions live in parent Recent approvals, but output still belongs to the child.
guard.record_result(child, state.pending_approvals[child], true)
state.pending_approvals[child] = nil
guard.touch()
assert(th.lines(board):find("Recent approvals · 1", 1, true), "child history heading has wrong count")
assert(not th.lines(board):find("Allowed  bash echo parked", 1, true), "child history must default hidden")
select("Recent approvals · 1")
key("<CR>")
guard.touch()
select("Allowed  bash echo parked")
assert(hints():find("t output", 1, true), "History lacks session-tail hint")
key("t")
check_open(child)

-- The buffer fallback hint follows selection too.
vim.o.laststatus = 3
select("output-child")
guard.touch()
assert(th.lines(board):find("t output", 1, true), "fallback lacks available output")
select("output-invoking")
guard.touch()
assert(th.lines(board):find("t output", 1, true), "fallback lacks empty session output hint")

-- Standalone live still opens a tail before any command runs.
yap.live(invoking)
local function tail_bar()
  return vim.api.nvim_eval_statusline(vim.wo.winbar, { winid = vim.api.nvim_get_current_win(), use_winbar = true }).str
end
assert(tail_bar():find("No tool output yet", 1, true), "empty tail has no explanation")
audit.tool_start(invoking, "echo first")
assert(not tail_bar():find("No tool output yet", 1, true), "tail kept empty indicator after output arrived")
check_open(invoking)
print("OK contextual Guard tail")
