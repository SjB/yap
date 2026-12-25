local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local fm = require("harness.model.frontmatter")
vim.o.columns, vim.o.lines, vim.o.hidden = 200, 60, true
local a = yap.new({ provider = "mock", model = "m1", hidden = true })
local b = yap.new({ provider = "mock", model = "m1", hidden = true })
fm.update(a, { description = "target-alpha" })
fm.update(b, { description = "target-beta" })
vim.api.nvim_set_current_buf(a)
local first = vim.api.nvim_get_current_win()
vim.cmd("vsplit")
local second = vim.api.nvim_get_current_win()
vim.api.nvim_set_current_buf(b)
guard.toggle(b)
local board, win = guard.buf(b), vim.api.nvim_get_current_win()
assert(vim.api.nvim_buf_get_name(board):find("Yap Board", 1, true), "old view name")
local function row(label)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(label, 1, true) then
      return i, line
    end
  end
  error("missing " .. label)
end
local function target(label)
  th.wait_until(function()
    local count, found = 0, false
    for _, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
      if line:find("○", 1, true) then
        count = count + 1
        found = label and line:find(label .. " ○", 1, true) ~= nil
      end
    end
    return label and count == 1 and found or not label and count == 0
  end, "wrong editing target: " .. th.lines(board), 2000, 20)
end
target("target-beta")
-- Selection is independent of the remembered destination.
vim.api.nvim_win_set_cursor(win, { row("target-alpha"), 0 })
target("target-beta")
-- Underline covers the description, never the circle or ID.
local line, text = row("target-beta")
for _, mark in
  ipairs(
    vim.api.nvim_buf_get_extmarks(
      board,
      vim.api.nvim_create_namespace("yap.guard.hl"),
      { line - 1, 0 },
      { line - 1, -1 },
      { details = true }
    )
  )
do
  if mark[4].hl_group == "YapGuardVisible" then
    local start = assert(text:find("target-beta", 1, true)) - 1
    assert(mark[3] == start and mark[4].end_col == start + #"target-beta", "circle was underlined")
  end
end
vim.api.nvim_set_current_win(first)
vim.api.nvim_set_current_win(win)
target("target-alpha")
-- Enter replaces the marked window, and the marker follows its new transcript.
vim.api.nvim_win_set_cursor(win, { row("target-beta"), 0 })
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "mtx", false)
assert(
  vim.api.nvim_get_current_win() == first and vim.api.nvim_win_get_buf(first) == b,
  "Enter did not reuse the marked window"
)
vim.api.nvim_set_current_win(win)
target("target-beta")
-- A normal non-session buffer is a valid destination but has no session marker.
vim.api.nvim_set_current_win(first)
vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(true, false))
vim.api.nvim_set_current_win(win)
target(nil)
-- Closing the destination uses the same fallback as Enter.
vim.api.nvim_win_close(first, true)
target("target-beta")
vim.cmd("tabnew")
guard.touch()
target(nil)
print("OK Board remembered editing target")
