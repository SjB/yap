local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local state = require("harness.state")
local parent = yap.new()
local real_system = vim.system
vim.system = function(cmd, opts, callback)
  if cmd[2] ~= "serve" then
    return real_system(cmd, opts, callback)
  end
  return { write = function() end, kill = function() end }
end

local real_now = vim.uv.now
local now = real_now()
vim.uv.now = function()
  return now
end
require("harness.client.subagent").start(parent, {
  id = "timer",
  name = "timer",
  system = "Test timer",
  task = "Wait",
  tools = { "read" },
})
local child = assert(state.subagent_children[parent].timer)
local turn = assert(state.running[child], "hidden child did not start its turn")
assert(turn.started_at == now, "hidden child did not record its dispatch time")
assert(vim.api.nvim_get_current_buf() == parent, "child stole focus")
assert(#vim.fn.win_findbuf(child) == 0, "child was shown before inspection")

local function row()
  local result
  vim.ui.select = function(items, opts)
    for _, item in ipairs(items) do
      if item.path == vim.b[child].yap_path then
        result = opts.format_item(item)
      end
    end
  end
  yap.sessions()
  assert(result, "child missing from picker")
  return result
end
local function elapsed(expected)
  local label = row()
  assert(label:find(expected .. " running", 1, true), "incorrect child elapsed time: " .. label)
end

elapsed("0s")
now = now + 65000
elapsed("1m")
yap.open(vim.b[child].yap_path)
assert(vim.api.nvim_get_current_buf() == child, "inspection did not open the child")
assert(state.running[child] == turn, "inspection replaced the running turn")
elapsed("1m")
yap.open(vim.b[parent].yap_path)
now = now + 60000
elapsed("2m")

state.running[child] = nil
assert(not row():find(" running", 1, true), "finished child retained an elapsed timer")
vim.uv.now = real_now
vim.system = real_system
print("OK subagent elapsed time")
