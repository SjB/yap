-- Stopping during a slow response waits for it to finish rather than
-- discarding a partial answer; the session remains writable afterwards.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ bin = vim.env.YAP_TEST_BIN or th.BIN, model_groups = th.MOCK })
local state = require("harness.state")

local buf = yap.new({ provider = "mock", model = "m1" })
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "Testing123" })
assert(yap.send(buf))
vim.wait(300)
-- Past the ten-second window the stop keeps the response; within it the
-- attempt would be discarded instead. Simulate a turn running that long.
state.running[buf].started_at = vim.uv.now() - 11000
local stop_map
for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
  if map.desc == "yap: stop in-flight request" then
    stop_map = map.callback
  end
end
assert(stop_map, "missing Ctrl-C mapping")
yap.compact("Do not send this compact")
assert(state.compact_queued[buf], "compaction did not queue")
stop_map()
assert(state.compact_queued[buf] == nil, "stopping did not cancel queued compaction")
assert(yap.is_running(buf), "first press interrupted the provider stream")
th.wait_until(function()
  return not yap.is_running(buf)
end, "turn did not stop", 10000, 20)
local all = th.lines(buf)
assert(all:find("late answer", 1, true), "stopping discarded the response")
local stop_marker = assert(all:match("<!%-%- yap:event (.-) %-%->"), "graceful stop left no marker")
local stop_event = vim.json.decode(stop_marker)
assert(stop_event.type == "turn_stopped" and stop_event.outcome == "stopped", "wrong stop marker: " .. stop_marker)
assert(require("harness.model.document").trailing_role(buf) == "user", "missing writable prompt")
assert(vim.api.nvim_win_get_cursor(0)[1] == vim.api.nvim_buf_line_count(buf), "cursor not at prompt")
vim.cmd("stopinsert")
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "Testing123 adjusted" })
assert(yap.send(buf))
th.wait_until(function()
  return not yap.is_running(buf)
end, "follow-up turn did not finish", 10000, 20)
all = th.lines(buf)
assert(all:find("Testing123 adjusted", 1, true), "follow-up prompt was lost")
assert(not all:find("Do not send this compact", 1, true), "cancelled compaction ran on follow-up")
print("OK early stop finishes response")
