-- Fold projection is cosmetic: a CTRL-C that lands while a fold Ex command
-- runs (Nvim reports it as "Keyboard interrupt" and clears got_int) must not
-- throw out of a stream flush's scheduled callback. Real failures propagate.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local fold = require("harness.ui.fold")

local buf = yap.new()
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# @system",
  "",
  "sys",
  "",
  "# @user",
  "",
  "Q1",
  "",
  "# @assistant",
  "",
  '<!-- yap:tool {"id":"t1","name":"bash","arguments":{}} -->',
  "result t1",
  "<!-- /yap:tool -->",
  "A1",
  "",
})

local real = vim.cmd
vim.cmd = function()
  error("Keyboard interrupt")
end
assert(
  pcall(function()
    fold.reconcile(buf, true)
  end),
  "an interrupt mid-fold-command must be swallowed"
)

vim.cmd = function()
  error("Vim:E492: Not an editor command")
end
local ok, err = pcall(function()
  fold.reconcile(buf, true)
end)
assert(not ok and tostring(err):find("E492", 1, true), "other errors must propagate")

vim.cmd = real
assert(
  pcall(function()
    fold.reconcile(buf, true)
  end),
  "a plain reconcile must pass"
)
print("OK fold_interrupt")
