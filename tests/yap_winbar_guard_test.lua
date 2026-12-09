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
local function check(status, group)
  local bar = left()
  local latch = "%#YapIsland# %*%#YapIslandGuardLatch#A%*"
  assert(bar:find("%#YapIslandIdle#" .. id, 1, true), "session ID moved: " .. bar)
  assert(bar:find(latch, 1, true), "island missing its closing latch: " .. bar)
  assert(bar:find("%#Yap" .. group .. "#" .. status, 1, true), "status changed: " .. bar)
  assert(bar:find(status, 1, true) < bar:find(latch, 1, true), "status moved next to the latch: " .. bar)
  assert(not bar:find(icons.auto_accept, 1, true), "old guard icon remains in the winbar: " .. bar)
end

local normal = left()
local normal_bar = yap.winbar(buf)
assert(normal:find("%#YapIdle#" .. icons.idle, 1, true), "idle status changed without guard")
assert(normal:find("%#YapIslandCap#" .. icons.cap_r, 1, true), "ordinary closing cap missing")
state.auto_accept[buf] = true
check(icons.idle, "Idle")
local rendered = vim.api.nvim_eval_statusline(yap.winbar(buf), { winid = 0, use_winbar = true, maxwidth = 200 }).str
assert(rendered:find(icons.cap_l .. " " .. id .. " │ " .. icons.idle .. "1 A", 1, true), "latch spacing in rollup island: " .. rendered)
local normal_rendered = vim.api.nvim_eval_statusline(normal_bar, { winid = 0, use_winbar = true, maxwidth = 200 }).str
local body = normal_rendered:match(vim.pesc(icons.cap_l) .. "(.-)" .. vim.pesc(icons.cap_r))
assert(body and rendered:find(icons.cap_l .. body .. "A", 1, true), "latch changed island contents or padding")
assert(vim.fn.strdisplaywidth(icons.cap_r) == 1, "latch must replace a one-cell cap")
assert(vim.fn.strdisplaywidth(rendered) == vim.fn.strdisplaywidth(normal_rendered), "latch widened the winbar")
local latch_hl = vim.api.nvim_get_hl(0, { name = "YapIslandGuardLatch", link = false })
assert(latch_hl.bg and latch_hl.fg and latch_hl.bold, "latch needs a contrasting background and bold text")
vim.api.nvim_set_hl(0, "DiagnosticInfo", { fg = 0x909090 })
vim.api.nvim_exec_autocmds("ColorScheme", { pattern = "test-guard-latch" })
assert(vim.api.nvim_get_hl(0, { name = "YapIslandGuardLatch", link = false }).bg == 0x909090, "latch ignored colorscheme")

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
assert(not left():find("YapIslandGuardLatch", 1, true), "latch remained after auto-accept was disabled")
state.auto_accept[buf] = true

-- Plain mode uses the same one-cell latch and leaves its status icon alone.
yap.config.nerd_font = false
yap.config.icons.auto_accept = "✓"
icons.cap_l, icons.cap_r = "[", "]"
check(icons.idle, "Idle")
local plain_rendered = vim.api.nvim_eval_statusline(yap.winbar(buf), { winid = 0, use_winbar = true, maxwidth = 200 }).str
assert(plain_rendered:find(icons.cap_l .. " " .. id .. " │ " .. icons.idle .. "1 A", 1, true), "plain-font island spacing changed: " .. plain_rendered)
-- In a narrow split the ID and rollup yield together; no orphan latch.
vim.cmd("vsplit")
vim.api.nvim_win_set_width(0, 12)
local narrow = left()
assert(not narrow:find("YapIslandGuardLatch", 1, true), "orphan latch in narrow winbar: " .. narrow)
assert(narrow:find("%#YapIdle#" .. icons.idle, 1, true), "narrow winbar lost its state icon")
vim.cmd("close")
state.auto_accept[buf] = nil
print("OK winbar_guard")
