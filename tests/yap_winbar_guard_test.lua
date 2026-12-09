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
local function rendered(bar)
  return vim.api.nvim_eval_statusline(bar, { winid = 0, use_winbar = true, maxwidth = 200 }).str
end
local function check(status, group)
  local bar = left()
  assert(bar:find("%#YapGuardCapLeft#" .. icons.cap_l, 1, true), "left bookend missing: " .. bar)
  assert(bar:find("%#YapGuardCapRight#" .. icons.cap_r, 1, true), "right bookend missing: " .. bar)
  assert(bar:find("%#YapIslandIdle#" .. id, 1, true), "session ID moved: " .. bar)
  assert(bar:find("%#Yap" .. group .. "#" .. status, 1, true), "status changed: " .. bar)
  assert(not bar:find(icons.auto_accept, 1, true), "guard glyph leaked into winbar: " .. bar)
end

local normal_bar = yap.winbar(buf)
assert(rendered(normal_bar):find(icons.cap_l .. " " .. id, 1, true), "island lost its inner padding")
assert(rendered(normal_bar):find(" " .. icons.cap_l .. " " .. id, 1, true), "island needs a leading gap")
assert(normal_bar:find("%#YapIslandCap#" .. icons.cap_l, 1, true), "normal left cap missing")
assert(normal_bar:find("%#YapIslandCap#" .. icons.cap_r, 1, true), "normal right cap missing")
state.auto_accept[buf] = true
check(icons.idle, "Idle")
assert(rendered(yap.winbar(buf)) == rendered(normal_bar), "guard changed island contents or spacing")

-- Both caps are real single-cell Neovim highlights, not extra text. They
-- share the same dimmed accent in each window state.
vim.api.nvim_set_hl(0, "WinBar", { bg = 0x202020 })
vim.api.nvim_set_hl(0, "WinBarNC", { bg = 0x303030 })
vim.api.nvim_set_hl(0, "DiagnosticInfo", { fg = 0x80c0a0 })
vim.api.nvim_exec_autocmds("ColorScheme", { pattern = "test-guard-bookends" })
local left_hl = vim.api.nvim_get_hl(0, { name = "YapGuardCapLeft", link = false })
local right_hl = vim.api.nvim_get_hl(0, { name = "YapGuardCapRight", link = false })
assert(left_hl.fg == 0x507060 and left_hl.bg == 0x202020, "left cap not softly tinted")
assert(right_hl.fg == left_hl.fg and right_hl.bg == left_hl.bg, "active caps differ")
local nc_left = vim.api.nvim_get_hl(0, { name = "YapGuardCapLeftNC", link = false })
local nc_right = vim.api.nvim_get_hl(0, { name = "YapGuardCapRightNC", link = false })
assert(nc_left.fg == 0x587868 and nc_left.bg == 0x303030, "inactive left cap background wrong")
assert(nc_right.fg == nc_left.fg and nc_right.bg == nc_left.bg, "inactive caps differ")
vim.cmd("vsplit")
local other = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_width(other, 20)
local original = vim.fn.win_getid(vim.fn.winnr("#"))
vim.g.statusline_winid = original
local inactive_bar = yap.winbar(buf)
vim.g.statusline_winid = nil
assert(inactive_bar:find("%#YapGuardCapLeftNC#" .. icons.cap_l, 1, true), "inactive left cap missing")
assert(inactive_bar:find("%#YapGuardCapRightNC#" .. icons.cap_r, 1, true), "inactive right cap missing")
vim.api.nvim_win_close(other, true)

state.running[buf] = {}
spinner.begin(buf)
check(spinner.glyph(buf), "BusySpin")
local before = vim.api.nvim_get_hl(0, { name = "YapBusySpin", link = false }).fg
spinner.start()
assert(vim.wait(500, function()
  return vim.api.nvim_get_hl(0, { name = "YapBusySpin", link = false }).fg ~= before
end, 20), "spinner stopped animating")
state.pending_approvals[buf] = { id = "parked" }
check(icons.approval, "Approval")
state.pending_approvals[buf] = nil
state.running[buf] = nil
spinner.cancel(buf)
spinner.stop_if_idle()
state.errors[buf] = "failed"
check(icons.error, "Error")
state.errors[buf] = nil
state.auto_accept[buf] = nil
assert(not left():find("YapGuardCap", 1, true), "bookends remained after auto-accept was disabled")
state.auto_accept[buf] = true

-- The plain preset keeps the same width and cap highlights.
yap.config.nerd_font = false
icons.cap_l, icons.cap_r = "[", "]"
check(icons.idle, "Idle")
local plain_on = rendered(yap.winbar(buf))
state.auto_accept[buf] = nil
local plain_off = rendered(yap.winbar(buf))
assert(plain_on == plain_off, "plain bookends changed the layout")
state.auto_accept[buf] = true
assert(plain_on:find("[ " .. id .. " │ " .. icons.idle .. "1 ]", 1, true), "plain-font island spacing changed: " .. plain_on)
vim.cmd("vsplit")
vim.api.nvim_win_set_width(0, 12)
local narrow = left()
assert(not narrow:find("YapGuardCap", 1, true), "orphan cap in narrow winbar: " .. narrow)
assert(narrow:find("%#YapIdle#" .. icons.idle, 1, true), "narrow winbar lost its state icon")
vim.cmd("close")
state.auto_accept[buf] = nil
print("OK winbar_guard")
