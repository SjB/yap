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
  local function find(nodes)
    for _, node in ipairs(nodes) do
      if node.buf == child then
        return node
      end
      local found = find(node.children or {})
      if found then
        return found
      end
    end
  end
  return assert(find(require("harness.ui.work").rows()), "child missing from live work view")
end
local function elapsed(expected)
  assert(row().elapsed == expected, "incorrect child elapsed time: " .. vim.inspect(row()))
  vim.ui.select = function(items)
    for _, item in ipairs(items) do
      assert(item.path ~= vim.b[child].yap_path, "running delegated child leaked into archive")
    end
  end
  yap.sessions()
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
assert(row().elapsed == "", "finished child retained an elapsed timer")
vim.uv.now = real_now
vim.system = real_system
print("OK subagent elapsed time")
