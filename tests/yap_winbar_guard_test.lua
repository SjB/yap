local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local state = require("harness.state")
local spinner = require("harness.ui.spinner")
yap.setup({ bin = th.BIN, model_groups = th.MOCK })
local buf = yap.new({ provider = "mock", model = "m1" })
local icons = yap.config.icons
local id = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":h:t")
local function left()
  return assert(yap.winbar(buf):match("^(.-)%%="))
end
local function check(status, group, marker)
  local bar = left()
  local prefix = "%#YapIslandGuard#" .. marker .. "%*%#YapIsland# %*%#YapIslandIdle#" .. id
  assert(bar:find(prefix, 1, true), "guard must sit before the id, inside the island: " .. bar)
  assert(bar:find("%#Yap" .. group .. "#" .. status, 1, true), "status changed: " .. bar)
  assert(bar:find(status, 1, true) < bar:find(prefix, 1, true), "status moved next to the id: " .. bar)
  assert(not bar:find("GuardMode", 1, true), "old status tint remains: " .. bar)
end

local normal = left()
assert(normal:find("%#YapIdle#" .. icons.idle, 1, true), "idle status changed without guard")
assert(not normal:find(icons.auto_accept, 1, true), "shield shown with auto-accept off")
state.auto_accept[buf] = true
check(icons.idle, "Idle", icons.auto_accept)
local rendered = vim.api.nvim_eval_statusline(yap.winbar(buf), { winid = 0, use_winbar = true, maxwidth = 200 }).str
assert(rendered:find(icons.cap_l .. " " .. icons.auto_accept .. " " .. id, 1, true), "guard spacing in ID island: " .. rendered)
local island = vim.api.nvim_get_hl(0, { name = "YapIslandIdle", link = false })
local guard = vim.api.nvim_get_hl(0, { name = "YapIslandGuard", link = false })
assert(guard.bg == island.bg and guard.fg ~= island.fg, "guard must contrast within the island")
vim.api.nvim_set_hl(0, "DiagnosticInfo", { fg = 0x909090 })
vim.api.nvim_exec_autocmds("ColorScheme", { pattern = "test-guard-island" })
assert(vim.api.nvim_get_hl(0, { name = "YapIslandGuard", link = false }).fg == 0x909090, "guard ignored colorscheme")

state.running[buf] = {}
spinner.begin(buf)
check(spinner.glyph(buf), "BusySpin", icons.auto_accept)
local before = vim.api.nvim_get_hl(0, { name = "YapBusySpin", link = false }).fg
spinner.start()
assert(vim.wait(500, function()
  return vim.api.nvim_get_hl(0, { name = "YapBusySpin", link = false }).fg ~= before
end, 20), "spinner stopped animating")
state.pending_approvals[buf] = { id = "parked" }
check(icons.approval, "Approval", icons.auto_accept)
state.pending_approvals[buf] = nil
state.running[buf] = nil
spinner.cancel(buf)
spinner.stop_if_idle()
state.errors[buf] = "failed"
check(icons.error, "Error", icons.auto_accept)
state.errors[buf] = nil
state.auto_accept[buf] = nil
assert(not left():find(icons.auto_accept, 1, true), "shield remained after auto-accept was disabled")
state.auto_accept[buf] = true

-- The plain preset uses the same position, spacing and untouched status.
yap.config.nerd_font = false
yap.config.icons.auto_accept = "✓"
check(icons.idle, "Idle", "✓")
local plain_rendered = vim.api.nvim_eval_statusline(yap.winbar(buf), { winid = 0, use_winbar = true, maxwidth = 200 }).str
assert(plain_rendered:find(icons.cap_l .. " ✓ " .. id, 1, true), "plain-font island spacing changed: " .. plain_rendered)
-- When the ID yields in a narrow split, the guard never becomes an orphan
-- beside the state icon or the remaining rollup chips.
vim.cmd("vsplit")
vim.api.nvim_win_set_width(0, 12)
local narrow = left()
assert(not narrow:find("✓", 1, true), "orphan guard icon in narrow winbar: " .. narrow)
assert(narrow:find("%#YapIdle#" .. icons.idle, 1, true), "narrow winbar lost its state icon")
vim.cmd("close")
state.auto_accept[buf] = nil
print("OK winbar_guard")
