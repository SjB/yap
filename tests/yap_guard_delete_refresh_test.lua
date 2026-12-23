local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local fm = require("harness.model.frontmatter")
vim.o.hidden = true
vim.o.columns = 140
local root = yap.new({ provider = "mock", model = "m1", hidden = true })
fm.update(root, { description = "delete-visibility" })
local editing = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(editing, root)
local owner = yap.new({ provider = "mock", model = "m1", hidden = true })
fm.update(owner, { description = "surviving-session" })
guard.toggle(owner)
local board = guard.buf(owner)
local board_win = vim.api.nvim_get_current_win()
local function circle()
  return th.lines(board):find("●", 1, true) ~= nil
end
assert(circle(), "visible transcript missing circle")
local cursor = vim.api.nvim_win_get_cursor(board_win)
vim.api.nvim_set_current_win(editing)
vim.bo[root].modified = false
vim.cmd("bdelete " .. root)
local after_delete = vim.api.nvim_get_current_win()
local refreshed = false
vim.schedule(function()
  refreshed = not circle()
end)
assert(
  vim.wait(1000, function()
    return refreshed
  end, 1),
  "bdelete visibility did not refresh on the next scheduled turn"
)
assert(vim.api.nvim_get_current_win() == after_delete, "refresh stole focus")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(board_win), cursor), "refresh moved Guard selection")
print("OK Guard buffer deletion refresh")
