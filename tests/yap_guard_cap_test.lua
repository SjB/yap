local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })

-- 31 settled approvals recorded this Neovim process.
for i = 1, 31 do
  guard.record_result(a, {
    id = "r" .. i,
    tool = "bash",
    command = vim.json.encode({ command = "echo resolved-" .. i }),
    reason = "resolved-" .. i,
  }, true)
end

guard.record_result(b, {
  id = "b1",
  tool = "bash",
  command = '{"command":"echo b"}',
  reason = "b-history",
}, true)

-- Park one approval.
state.running[a] = {}
state.pending_approvals[a] = {
  id = "parked-1",
  tool = "bash",
  command = vim.json.encode({ command = "rm -rf /" }),
  reason = "parked-but-visible",
  ts = os.date("%Y-%m-%dT%H:%M:%S", os.time() - 1000),
}

guard.toggle(a)
local board = vim.api.nvim_get_current_buf()
local text = th.lines(board)
assert(text:find("$ rm -rf /", 1, true), "parked approval dropped by cap: " .. text)

-- Only the newest 30 settled rows are listed (the oldest is capped away).
local n = 0
for _ in text:gmatch("resolved%-%d+") do
  n = n + 1
end
assert(n == 30, "expected 30 settled rows, got " .. n)
assert(not text:match("resolved%-1%f[%D]"), "oldest settled row was not capped")
assert(text:find("resolved-31", 1, true), "newest settled row was capped")

-- A settled row recorded after the board is open shows on the next touch.
guard.record_result(a, {
  id = "r32",
  tool = "bash",
  command = '{"command":"echo new-decision"}',
  reason = "new-decision",
}, false)
guard.touch(a)
text = th.lines(board)
assert(text:find("new-decision", 1, true), "new decision not reflected in board: " .. text)
assert(text:find("bash echo b", 1, true), "global board is missing B history")
local histories = state.settled_approvals
assert(#histories[vim.b[a].yap_path] == 30, "A history cap changed")
assert(#histories[vim.b[b].yap_path] == 1, "A cap changed B history storage")
guard.toggle(b) -- close the visible A projection, regardless of invoking owner
guard.toggle(b) -- open B
assert(th.lines(guard.buf(b)):find("bash echo b", 1, true), "A cap dropped B's history")
guard.toggle(b)

state.pending_approvals[a] = nil
state.running[a] = nil
print("OK guard cap")
