-- yap-test: slow mock_model_switch
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local icons = require("harness").config.icons

local buf = yap.new()
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "do some work" })
yap.send(buf)
th.wait_until(function()
  return yap.is_running(buf)
end, "turn did not start")
-- Let the serve backend set up its update channel and start the slow tool
-- (sleep 1.5s), so the switch lands mid-turn at the next model boundary.
vim.wait(400)

yap.change_model("mock/m2")
-- The switch is queued for the next model boundary: the winbar advertises it
-- with the pending-switch icon while the turn keeps running.
assert(yap.winbar(buf):find(icons.model_switch, 1, true), "pending model switch icon missing: " .. yap.winbar(buf))

th.wait_until(function()
  return not yap.is_running(buf)
end, "turn did not complete", 15000, 100)
vim.wait(200)

assert(
  not yap.winbar(buf):find(icons.model_switch, 1, true),
  "pending model switch icon lingered after delivery: " .. yap.winbar(buf)
)

local t = th.lines(buf)
assert(t:find('<!-- yap:model {"from":"mock/m1","to":"mock/m2"} -->', 1, true), "model marker missing:\n" .. t)
assert(t:find("answer from m2", 1, true), "switch did not reach the model:\n" .. t)
assert(not t:find("answer from m1", 1, true), "still answered with the old model:\n" .. t)

print("OK model switch")
