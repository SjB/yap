local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local document = require("harness.model.document")

-- String-valued buffer writes must preserve empty chunks, trailing newlines,
-- and partial UTF-8 bytes exactly as the former split-and-write path did.
for _, text in ipairs({ "", "x", "x\n", "x\n\n", "\n", "é\ntext", "\xc3", "\xa9" }) do
  local actual = vim.api.nvim_create_buf(false, true)
  local expected = vim.api.nvim_create_buf(false, true)
  for _, buf in ipairs({ actual, expected }) do
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "head", "tail" })
  end
  document.append_text(actual, text)
  vim.api.nvim_buf_set_text(expected, 1, 4, 1, 4, vim.split(text, "\n", { plain = true }))
  assert(
    vim.deep_equal(vim.api.nvim_buf_get_lines(actual, 0, -1, false), vim.api.nvim_buf_get_lines(expected, 0, -1, false)),
    "streaming append changed bytes for " .. vim.inspect(text)
  )
  vim.api.nvim_buf_delete(actual, { force = true })
  vim.api.nvim_buf_delete(expected, { force = true })
end

-- Appending into an empty line makes Neovim move a cursor at column zero
-- to the last inserted character. Appends must preserve the reader's place
-- even when tail-following is paused or disabled.
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "head", "" })
vim.api.nvim_win_set_cursor(0, { 2, 0 })
vim.cmd("normal! 0")
document.append_text(buf, "streamed text")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(0), { 2, 0 }), "empty-tail append moved cursor to EOL")
document.append_text(buf, " continues\nnext line")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(0), { 2, 0 }), "later append moved parked cursor")

-- A paused window and a follower can share the same empty tail. Only the
-- follower should advance; both must keep column zero.
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "head", "" })
vim.api.nvim_win_set_cursor(0, { 2, 0 })
local paused = vim.api.nvim_get_current_win()
vim.cmd("vsplit")
local follower = vim.api.nvim_get_current_win()
local wins, expected = document.following_windows(buf), {}
document.sync_followers(buf, wins, expected, { [paused] = true })
document.append_text(buf, "streamed text\nnext line")
document.follow_windows(buf, wins, expected)
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(paused), { 2, 0 }), "paused follower moved to EOL")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(follower), { 3, 0 }), "active follower did not advance")

print("OK streaming string writes")
