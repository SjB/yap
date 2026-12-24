local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local guard = require("harness.ui.guard")
vim.o.laststatus = 2
vim.o.columns = 120
local owner = yap.new({ provider = "mock", model = "m1" })
guard.toggle(owner)
local win, board = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()

local function theme(fg, bg)
  for _, base in ipairs({ "Normal", "StatusLine", "StatusLineNC" }) do
    vim.api.nvim_set_hl(0, base, { fg = fg, bg = bg })
  end
  vim.api.nvim_exec_autocmds("ColorScheme", {})
  for _, suffix in ipairs({ "", "Status", "StatusNC" }) do
    local label = vim.api.nvim_get_hl(0, { name = "YapGuardHint" .. suffix, link = false })
    local key = vim.api.nvim_get_hl(0, { name = "YapGuardKey" .. suffix, link = false })
    assert(label.fg == fg and label.bg == bg, "labels lost theme colours")
    assert(key.fg == fg and key.bg == bg and key.bold and not key.italic, "keys lost theme colours/bold")
  end
end
theme(0xdddddd, 0x222222)
theme(0x222222, 0xeeeeee)
vim.api.nvim_set_hl(0, "YapGuardKey", { fg = 0xff0000 })
vim.api.nvim_exec_autocmds("ColorScheme", {})
assert(vim.api.nvim_get_hl(0, { name = "YapGuardKey", link = false }).fg == 0xff0000, "lost user override")

local raw = guard.statusline()
assert(raw:find("YapGuardKeyStatus#", 1, true), "active bar uses wrong surface")
local rendered = vim.api.nvim_eval_statusline(raw, { winid = win, maxwidth = 100 }).str
assert(rendered:match("Enter open · t output%s+%? help $"), "wrong actions: " .. rendered)
assert(vim.fn.strdisplaywidth(rendered) == 100, "help is not right-aligned")
vim.cmd("wincmd p")
vim.g.statusline_winid = win
assert(guard.statusline():find("YapGuardKeyStatusNC#", 1, true), "inactive bar uses active surface")
vim.g.statusline_winid = nil
vim.api.nvim_set_current_win(win)
for _, laststatus in ipairs({ 0, 3 }) do
  vim.o.laststatus = laststatus
  guard.touch()
  local lines = vim.api.nvim_buf_get_lines(board, 0, -1, false)
  assert(lines[#lines] == "Enter open · t output · ? help", "fallback must keep help inline")
  local marks = vim.api.nvim_buf_get_extmarks(
    board,
    vim.api.nvim_create_namespace("yap.guard.hl"),
    { #lines - 1, 0 },
    { #lines - 1, -1 },
    { details = true }
  )
  local key = false
  for _, mark in ipairs(marks) do
    assert(not mark[4].hl_group:find("Status", 1, true), "fallback uses statusline colours")
    key = key or mark[4].hl_group == "YapGuardKey"
  end
  assert(key, "fallback keys lack highlighting")
end
print("OK guard help bar")
