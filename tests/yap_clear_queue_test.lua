local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local icons = require("harness").config.icons

local buf = yap.new()
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "do some work" })
yap.send(buf)
th.wait_until(function()
  return yap.is_running(buf)
end, "turn did not start")
-- Let the serve backend start the slow tool (sleep 1.5s) so the clear queues
-- mid-turn rather than running immediately.
vim.wait(400)

-- :YapClear while running queues instead of refusing: the winbar advertises
-- it with the broom icon while the turn keeps running.
yap.clear(buf, 0)
assert(yap.winbar(buf):find(icons.clear, 1, true), "queued clear icon missing: " .. yap.winbar(buf))

th.wait_until(function()
  return not yap.is_running(buf)
end, "turn did not complete", 15000, 100)
vim.wait(200)

assert(not yap.winbar(buf):find(icons.clear, 1, true), "queued clear icon lingered after the turn: " .. yap.winbar(buf))

local t = th.lines(buf)
assert(not t:find("tool%-done", 1, true), "tool output was not cleared after the queued clear:\n" .. t)
assert(t:find("[output cleared", 1, true), "no placeholder after the queued clear:\n" .. t)
local json = assert(t:match("<!%-%- yap:event (.-) %-%->"), "clear marker missing")
local event = vim.json.decode(json)
assert(event.type == "tool_output_cleared" and event.count == 1 and event.ts:match("Z$"))
yap.clear(buf, 0)
assert(t == th.lines(buf), "no-op clear left a trace")

print("OK queued clear")
