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
audit.tool_start(parent, "echo parent")
audit.tool_start(child, "echo child")
state.live_logs[child] = { log = { pending = "" } }
audit.tool_output(child, "log", "child output\n")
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
  error("missing row: " .. label)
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
select("output-invoking")
assert(not hints():find("session output", 1, true), "empty session advertises output")
local empty_tail = yap.tail_buffer(invoking)
key("t")
assert(vim.api.nvim_get_current_win() == win and yap.tail_buffer(invoking) == empty_tail, "t opened an empty tail")
select("output-child")
assert(hints():find("t session output", 1, true), "child tail not advertised")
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
select("not-run-yet")
assert(not hints():find("session output", 1, true), "parked call advertises earlier output")
key("t")
assert(vim.api.nvim_get_current_win() == win, "parked call opened output")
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

-- Child decisions live in parent History, but output still belongs to the child.
guard.record_result(child, state.pending_approvals[child], true)
state.pending_approvals[child] = nil
guard.touch()
select("not-run-yet")
assert(hints():find("t session output", 1, true), "History lacks session-tail hint")
key("t")
check_open(child)

-- The buffer fallback hint follows selection too.
vim.o.laststatus = 3
select("output-child")
guard.touch()
assert(th.lines(board):find("t session output", 1, true), "fallback lacks available output")
select("output-invoking")
guard.touch()
assert(not th.lines(board):find("t session output", 1, true), "fallback advertises empty output")

-- Standalone live still opens a tail before any command runs.
yap.live(invoking)
check_open(invoking)
print("OK contextual Guard tail")
