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
local function tinted(glyph, group)
  local bar = left()
  assert(bar:find("%#YapGuardMode" .. group .. "#" .. glyph, 1, true), "status cell not tinted: " .. bar)
  assert(not bar:find(icons.auto_accept, 1, true), "old shield still shown in winbar: " .. bar)
  return bar
end

local normal = left()
assert(normal:find("%#YapIdle#" .. icons.idle, 1, true), "idle status changed without guard")
state.auto_accept[buf] = true
tinted(icons.idle, "Idle")
local guard_hl = vim.api.nvim_get_hl(0, { name = "YapGuardModeIdle", link = false })
assert(guard_hl.bg, "auto-accept needs a visible background")
assert(guard_hl.fg == vim.api.nvim_get_hl(0, { name = "YapIdle", link = false }).fg, "idle foreground changed")
vim.api.nvim_set_hl(0, "WinBar", { bg = 0x101010 })
vim.api.nvim_set_hl(0, "DiagnosticInfo", { fg = 0x909090 })
vim.api.nvim_exec_autocmds("ColorScheme", { pattern = "test-guard-tint" })
assert(vim.api.nvim_get_hl(0, { name = "YapGuardModeIdle", link = false }).bg == 0x272727, "tint ignored colorscheme")

state.running[buf] = {}
spinner.begin(buf)
tinted(spinner.glyph(buf), "BusySpin")
local spin_before = vim.api.nvim_get_hl(0, { name = "YapGuardModeBusySpin", link = false })
spinner.start()
assert(vim.wait(500, function()
  return vim.api.nvim_get_hl(0, { name = "YapGuardModeBusySpin", link = false }).fg ~= spin_before.fg
end, 20), "guard spinner did not animate its foreground")
assert(vim.api.nvim_get_hl(0, { name = "YapGuardModeBusySpin", link = false }).bg == spin_before.bg, "spinner lost its tint")
assert(
  vim.api.nvim_get_hl(0, { name = "YapGuardModeBusySpin", link = false }).fg
    == vim.api.nvim_get_hl(0, { name = "YapBusySpin", link = false }).fg,
  "spinner colors diverged"
)
state.pending_approvals[buf] = { id = "parked" }
tinted(icons.approval, "Approval")
assert(
  vim.api.nvim_get_hl(0, { name = "YapGuardModeApproval", link = false }).fg
    == vim.api.nvim_get_hl(0, { name = "YapApproval", link = false }).fg,
  "approval foreground changed"
)
state.pending_approvals[buf] = nil
state.running[buf] = nil
spinner.cancel(buf)
spinner.stop_if_idle()
state.errors[buf] = "failed"
tinted(icons.error, "Error")
state.errors[buf] = nil
state.auto_accept[buf] = nil
assert(not left():find("YapGuardMode", 1, true), "tint remained after auto-accept was disabled")
state.auto_accept[buf] = true

-- Plain-Unicode mode retains the existing indicator and order, without tint.
yap.config.nerd_font = false
yap.config.icons.auto_accept = "✓"
local plain = left()
assert(plain:find("%#YapNeeds#✓", 1, true) < plain:find(icons.idle, 1, true), "plain order changed: " .. plain)
assert(not plain:find("YapGuardMode", 1, true), "Nerd Font styling leaked into plain mode")
state.auto_accept[buf] = nil
print("OK winbar_guard")
