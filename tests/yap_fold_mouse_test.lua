local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local fold = require("harness.ui.fold")

local buf = yap.new()
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# @system",
  "instructions",
  "",
  "# @user",
  "hi",
  "",
  "# @assistant",
  "<!-- yap:thinking",
  "hmm",
  "-->",
  "",
  '<!-- yap:tool {"id":"b1","name":"bash","arguments":{}} -->',
  "result",
  "<!-- /yap:tool -->",
  "",
})
fold.setup_buffer(buf) -- default view 2: thinking/tool regions folded
local win = vim.api.nvim_get_current_win()

local think, tool = 8, 12
assert(vim.fn.foldclosed(think) == think, "thinking folded by default")
assert(vim.fn.foldclosed(tool) == tool, "tool folded by default")

-- The <LeftMouse> mapping is an expr map bound to this buffer.
local mouse_map = vim.fn.maparg("<LeftMouse>", "n", false, true)
assert(
  mouse_map and mouse_map.expr == 1 and mouse_map.buffer == 1,
  "expr <LeftMouse> map missing: " .. vim.inspect(mouse_map)
)

local real_getmousepos = vim.fn.getmousepos
local function aim_at(line)
  vim.fn.getmousepos = function()
    return { winid = win, line = line, column = 1, screenrow = 0, screencol = 0 }
  end
end
local function click(line)
  aim_at(line)
  vim.api.nvim_feedkeys(vim.keycode("<LeftMouse>"), "mtx", false)
end

-- A click on open content defers to native handling and changes nothing.
aim_at(4)
assert(fold.mouse_left() == "<LeftMouse>", "non-fold click should defer to native")
assert(vim.fn.foldclosed(think) == think and vim.fn.foldclosed(tool) == tool, "non-fold click changed folds")

-- A click on a closed fold opens just that fold and consumes the click.
click(think)
assert(vim.api.nvim_win_get_cursor(win)[1] == think, "click did not move the cursor to the fold header")
assert(
  vim.api.nvim_win_get_cursor(win)[2] == 0,
  "a closed fold is one visual row, so the cursor lands in column 0"
)
assert(vim.fn.foldclosed(think) == -1, "click did not open the thinking fold")
assert(vim.fn.foldclosed(tool) == tool, "click opened an unrelated fold")

-- A second click on the header now falls through to native handling instead of
-- closing what the first click opened.
aim_at(think)
assert(fold.mouse_left() == "<LeftMouse>", "a click on the reopened header should defer")
assert(vim.fn.foldclosed(think) == -1, "the second click closed the fold")

-- The open is a persistent pin, like <Tab>: an append re-applies and keeps it.
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "# @user", "", "next", "" })
fold.after_append(buf, { "# @user", "" })
assert(vim.fn.foldclosed(think) == -1, "append lost the click-opened pin")

-- The other fold opens independently from the already-reconciled projection.
local real_reconcile = fold.reconcile
fold.reconcile = function()
  error("mouse open must not reconcile")
end
click(tool)
assert(vim.fn.foldclosed(tool) == -1, "click did not open the tool fold")
fold.reconcile = real_reconcile
aim_at(4)
assert(fold.mouse_left() == "<LeftMouse>", "open-content click should defer")

-- A click in another split takes focus there, like a native click, and a buffer
-- without session folds (the guard board) opens through the same path.
vim.cmd("split")
local other_win = vim.api.nvim_get_current_win()
local other_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(other_buf)
vim.api.nvim_buf_set_lines(other_buf, 0, -1, false, { "head", "one", "two", "three", "tail" })
vim.wo.foldmethod = "manual"
vim.wo.foldminlines = 0
vim.cmd("2,4fold")
vim.cmd("wincmd p")
assert(vim.api.nvim_get_current_win() ~= other_win, "split setup lost the session window")
fold.open_clicked_fold(other_win, 3)
assert(vim.api.nvim_get_current_win() == other_win, "the click did not focus the clicked split")
assert(vim.fn.foldclosed(2) == -1, "the click did not open the fold in the clicked split")
assert(vim.api.nvim_win_get_cursor(other_win)[1] == 2, "the click did not land on the fold header")
vim.cmd("close")

vim.fn.getmousepos = real_getmousepos
print("OK fold_mouse")
