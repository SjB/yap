local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, sessions_dir = vim.fn.tempname(), model_groups = th.MOCK })
local api = vim.api
local guard = require("harness.ui.guard")
local drawer = require("harness.ui.drawer")
local fold = require("harness.ui.fold")

-- Distinct defaults expose panel writes that accidentally use :set semantics.
local defaults = {
  foldenable = true,
  foldmethod = "indent",
  spell = true,
  statusline = "editor",
  winbar = "editor",
  signcolumn = "yes",
}
for name, value in pairs(defaults) do
  api.nvim_set_option_value(name, value, { scope = "global" })
end
local owner = yap.new({ provider = "mock", model = "m1" })
local owner_win = api.nvim_get_current_win()
local function check_defaults()
  for name, value in pairs(defaults) do
    assert(api.nvim_get_option_value(name, { scope = "global" }) == value, "panel leaked " .. name)
  end
  assert(vim.wo[owner_win].foldenable, "panel disabled transcript folding")
end

guard.toggle(owner)
assert(not vim.wo.foldenable, "Guard should not display native folds")
check_defaults()
guard.toggle(owner)
local utility = api.nvim_create_buf(false, true)
local win = drawer.utility(owner, utility, 5)
assert(not vim.wo[win].foldenable, "utility should not display native folds")
check_defaults()

-- Reusing a panel window must not leave the new transcript's controls inert.
api.nvim_set_current_win(win)
local transcript = yap.new({ provider = "mock", model = "m1" })
api.nvim_buf_set_lines(transcript, 0, -1, false, { "# @assistant", "answer", "# @user", "question" })
fold.set_view_level(1)
assert(vim.wo.foldenable and vim.fn.foldclosed(1) == 1, "reused panel cannot fold transcript")
check_defaults()
print("OK panel fold isolation")
