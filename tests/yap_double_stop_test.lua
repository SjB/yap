-- The first stop lets a tool finish; the second kills the backend and its
-- tool process group without waiting for the tool's sleep.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ bin = vim.env.YAP_TEST_BIN or th.BIN, model_groups = th.MOCK })
local state = require("harness.state")

local function start(prompt)
  local buf = yap.new({ provider = "mock", model = "m1" })
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { prompt })
  assert(yap.send(buf))
  th.wait_until(function()
    return state.live[buf] and state.live[buf].name == "bash"
  end, "bash never started", 5000, 10)
  local stop_map
  for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    if map.desc == "yap: stop in-flight request" then
      stop_map = map.callback
    end
  end
  assert(stop_map)
  return buf, stop_map
end

local buf, stop = start("graceful")
local process = state.servers[buf]
-- Past the ten-second window a stop keeps the partial; simulate a turn that
-- has been running that long.
state.running[buf].started_at = vim.uv.now() - 11000
stop()
assert(state.servers[buf] == process and yap.is_running(buf), "first stop killed the backend")
local bar = yap.winbar(buf)
local adjacent = "%#YapNeeds#" .. yap.config.icons.stopped .. "%*%#YapBusySpin#"
assert(bar:find(adjacent, 1, true), "stop icon is not beside the spinner")
vim.wait(200)
assert(yap.is_running(buf), "first stop cancelled the running tool")
th.wait_until(function()
  return not yap.is_running(buf)
end, "tool did not finish", 5000, 10)
local transcript = th.lines(buf)
assert(transcript:find("1\n2\n3\nfinished", 1, true), "first stop did not preserve the full counting tool result")
assert(not transcript:find("unexpected next model step", 1, true), "continued to another model step")
local stop_marker = assert(transcript:match("<!%-%- yap:event (.-) %-%->"), "graceful stop left no marker")
local stop_event = vim.json.decode(stop_marker)
assert(stop_event.type == "turn_stopped" and stop_event.outcome == "stopped", "wrong graceful marker: " .. stop_marker)
assert(state.servers[buf] == process and state.stopped[buf], "graceful stop lost backend or status")
vim.cmd("stopinsert")

local hard, hard_stop = start("hard")
-- Cancelled right away: the attempt is abandoned, so the partial is removed
-- and the sent prompt restored.
hard_stop()
assert(yap.is_running(hard), "first press did not leave the tool running")
hard_stop()
th.wait_until(function()
  return not yap.is_running(hard)
end, "second stop waited for bash", 1500, 10)
assert(not state.servers[hard] and not state.errors[hard], "hard stop left backend or error")
local hard_transcript = th.lines(hard)
assert(not hard_transcript:find("\n10\ntoo-late", 1, true), "hard stop let the counting tool complete")
assert(not hard_transcript:find("# @assistant", 1, true), "early hard stop kept the partial reply")
local hard_marker = assert(hard_transcript:match("<!%-%- yap:event (.-) %-%->"), "hard stop left no marker")
local hard_event = vim.json.decode(hard_marker)
assert(hard_event.type == "turn_stopped" and hard_event.outcome == "discarded", "wrong hard marker: " .. hard_marker)
assert(require("harness.model.document").trailing_role(hard) == "user", "no writable prompt")
-- A hard stop restores the original message, so the cursor returns to it for
-- editing rather than landing on the stop marker appended below it.
local hard_cursor = vim.api.nvim_win_get_cursor(0)[1]
assert(
  vim.api.nvim_buf_get_lines(hard, hard_cursor - 1, hard_cursor, false)[1] == "hard",
  "hard stop did not return the cursor to the restored message"
)
assert(not yap.winbar(hard):find("YapBusySpin", 1, true), "stopping spinner lingered")
vim.cmd("stopinsert")
vim.api.nvim_buf_set_lines(hard, -1, -1, false, { "restart" })
assert(yap.send(hard), "could not restart backend")
th.wait_until(function()
  return not yap.is_running(hard)
end, "restart did not complete", 5000, 10)
assert(state.servers[hard] ~= process, "reused dead backend")

-- A hard quit after the window keeps the context: the kill ends the wait, it
-- does not decide what to keep.
local late, late_stop = start("hard")
state.running[late].started_at = vim.uv.now() - 11000
late_stop()
late_stop()
th.wait_until(function()
  return not yap.is_running(late)
end, "late hard stop waited for bash", 1500, 10)
local late_transcript = th.lines(late)
assert(late_transcript:find("# @assistant", 1, true), "late hard stop dropped the reply")
assert(late_transcript:match("# @user\n$"), "late hard stop did not open a fresh prompt")
local late_marker = assert(late_transcript:match("<!%-%- yap:event (.-) %-%->"), "late hard stop left no marker")
local late_event = vim.json.decode(late_marker)
assert(late_event.type == "turn_stopped" and late_event.outcome == "killed", "wrong late hard marker: " .. late_marker)
print("OK graceful and hard Ctrl-C")
