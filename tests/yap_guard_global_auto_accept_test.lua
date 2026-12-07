-- `A` on the guard board toggles global auto-accept: it sweeps parked
-- approvals across every open session as Run, shows "auto all" in the winbar,
-- and leaves per-session `a` flags alone. Like `a`, it is in-memory only and
-- never persisted.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
vim.o.columns = 200
local state = require("harness.state")
local guard = require("harness.ui.guard")
local winbar = require("harness.ui.winbar")

local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })

local function park(buf, id, reason)
  state.pending_approvals[buf] = {
    id = id,
    tool = "bash",
    command = vim.json.encode({ command = "echo " .. id }),
    reason = reason,
    ts = os.date("%Y-%m-%dT%H:%M:%S"),
  }
end

local function bar_text()
  return guard.winbar()
end

park(a, "ga", "global-a")
park(b, "gb", "global-b")

guard.toggle()
local board = vim.api.nvim_get_current_buf()
assert(vim.fn.bufname(board) == "Yap Guard", "guard board did not open")
assert(bar_text():find("Parked 2", 1, true), "winbar missing parked count: " .. bar_text())
assert(not bar_text():find("auto all", 1, true), "global marker shown while off")

-- `A` sweeps every session's parked approval at once.
vim.api.nvim_feedkeys("A", "mtx", false)
assert(state.auto_accept_global == true, "`A` did not enable global auto-accept")
assert(state.pending_approvals[a] == nil, "global auto-accept did not sweep session a")
assert(state.pending_approvals[b] == nil, "global auto-accept did not sweep session b")
local icon = yap.config.icons.auto_accept
assert(bar_text():find(icon .. " auto all", 1, true), "guard winbar missing global marker after toggle on")
for _, chat in ipairs({ a, b }) do
  assert(winbar.winbar(chat):find(icon, 1, true), "session winbar missing global marker")
end

-- `A` toggles off; per-session `a` flags are unaffected.
vim.api.nvim_feedkeys("A", "mtx", false)
assert(state.auto_accept_global == false, "`A` did not disable global auto-accept")
assert(not bar_text():find("auto all", 1, true), "global marker shown while off")

guard.toggle() -- close
print("OK guard global auto-accept")
