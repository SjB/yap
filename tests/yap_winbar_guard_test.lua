local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local state = require("harness.state")
local spinner = require("harness.ui.spinner")
yap.setup({ bin = th.BIN, model_groups = th.MOCK })
local buf = yap.new({ provider = "mock", model = "m1" })
local icons = yap.config.icons
local function left()
  return assert(yap.winbar(buf):match("^(.-)%%="))
end
local function after(primary, bar)
  local status = assert(bar:find(primary, 1, true), "missing status: " .. bar)
  local shield = assert(bar:find("%#YapGuard#" .. icons.auto_accept, 1, true), "missing colored shield: " .. bar)
  assert(status < shield, "guard shield should follow status: " .. bar)
end

assert(icons.auto_accept == vim.fn.nr2char(0xF0498), "expected the plain Nerd Font shield")
assert(vim.api.nvim_get_hl(0, { name = "YapGuard" }).link == "DiagnosticInfo", "guard needs a distinct color")
state.auto_accept[buf] = true
after(icons.idle, left())
state.running[buf] = {}
spinner.begin(buf)
after(spinner.glyph(buf), left())
state.pending_approvals[buf] = { id = "parked" }
after(icons.approval, left())
state.pending_approvals[buf] = nil
state.running[buf] = nil
spinner.cancel(buf)

-- Plain-Unicode mode retains the existing indicator and order.
yap.config.nerd_font = false
yap.config.icons.auto_accept = "✓"
local plain = left()
assert(plain:find("%#YapNeeds#✓", 1, true) < plain:find(icons.idle, 1, true), "plain order changed: " .. plain)
assert(not plain:find("%#YapGuard#", 1, true), "Nerd Font styling leaked into plain mode")
state.auto_accept[buf] = nil
print("OK winbar_guard")
