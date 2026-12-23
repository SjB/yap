local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local state = require("harness.state")
local fm = require("harness.model.frontmatter")
vim.o.lines = 70
vim.o.columns = 200
vim.o.hidden = true

local root = yap.new({ provider = "mock", model = "m1", hidden = true })
local child = yap.new({ provider = "mock", model = "m1", hidden = true, agent = "split-scout" })
fm.update(root, { description = "split-root" })
vim.b[child].yap_subagent_parent = root
vim.b[child].yap_subagent_id = "split-scout"
state.subagent_children[root] = { scout = child }
vim.api.nvim_buf_set_lines(child, 0, -1, false, {
  "# @assistant",
  "",
  '<!-- yap:tool {"id":"repeat","name":"bash","arguments":{}} -->',
  "first",
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"repeat","name":"bash","arguments":{}} -->',
  "second",
  "<!-- /yap:tool -->",
})
state.last_tool_call[child] = { id = "repeat", occurrence = 2 }
state.pending_approvals[child] = {
  id = "split-approval",
  tool = "bash",
  command = '{"command":"echo split-call"}',
  reason = "split inspection",
}
state.running[child] = { paused_follow = {} }

-- An already-visible transcript must not steal focus from the new split.
local visible = vim.api.nvim_get_current_win()
vim.api.nvim_set_current_buf(child)
vim.api.nvim_win_set_cursor(visible, { 1, 0 })
vim.cmd("vnew")
local older = vim.api.nvim_get_current_win()
vim.cmd("vnew")
local latest = vim.api.nvim_get_current_win()
guard.toggle(root)
local board = guard.buf(root)
local board_win = vim.api.nvim_get_current_win()

local function select(needle)
  vim.api.nvim_set_current_win(board_win)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(needle, 1, true) then
      vim.api.nvim_win_set_cursor(board_win, { i, 0 })
      return
    end
  end
  error("missing Guard row: " .. needle)
end

local function inspect(key, needle, expected, anchor, call_line)
  vim.api.nvim_set_current_win(anchor)
  local anchor_buf = vim.api.nvim_win_get_buf(anchor)
  select(needle)
  local mapping = vim.fn.maparg(key, "n", false, true)
  assert(mapping.buffer == 1, "missing Guard-local " .. key)
  local before = vim.api.nvim_tabpage_list_wins(0)
  local board_height = vim.api.nvim_win_get_height(board_win)
  vim.api.nvim_feedkeys(vim.keycode(key), "mtx", false)
  local win = vim.api.nvim_get_current_win()
  assert(#vim.api.nvim_tabpage_list_wins(0) == #before + 1, key .. " did not create exactly one split")
  assert(not vim.tbl_contains(before, win), key .. " did not focus the new window")
  assert(vim.api.nvim_win_get_buf(win) == expected, key .. " opened the wrong transcript")
  assert(vim.api.nvim_win_get_buf(anchor) == anchor_buf, key .. " replaced the anchor buffer")
  assert(vim.api.nvim_win_is_valid(board_win) and vim.api.nvim_win_get_buf(board_win) == board, "split replaced Guard")
  -- equalalways may resize widths when splitting a normal editing window.
  assert(vim.api.nvim_win_get_height(board_win) == board_height, "split changed Guard height")
  local pos, anchor_pos = vim.api.nvim_win_get_position(win), vim.api.nvim_win_get_position(anchor)
  if key == "<C-w>v" then
    assert(
      pos[1] == anchor_pos[1] and vim.api.nvim_win_get_height(win) == vim.api.nvim_win_get_height(anchor),
      "vertical split was not beside the editing anchor"
    )
  else
    assert(
      pos[2] == anchor_pos[2] and vim.api.nvim_win_get_width(win) == vim.api.nvim_win_get_width(anchor),
      "horizontal split was not above/below the editing anchor"
    )
  end
  if call_line then
    assert(vim.api.nvim_win_get_cursor(win)[1] == call_line, "split revealed the wrong call occurrence")
    assert(not state.running[expected].paused_follow[win], "session split unexpectedly paused call follow")
  end
  assert(vim.api.nvim_win_get_cursor(visible)[1] == 1, "split moved the existing transcript view")
  vim.api.nvim_win_close(win, true)
end

for _, key in ipairs({ "<C-w>v", "<C-w>s" }) do
  inspect(key, "split-root", root, latest)
  inspect(key, "split-scout", child, latest)
  inspect(key, "$ echo split-call", child, latest, 1)

  -- A closed most-recent editing window falls back to the surviving MRU.
  vim.api.nvim_set_current_win(older)
  vim.cmd("vnew")
  local deleted = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(board_win)
  vim.api.nvim_win_close(deleted, true)
  -- Do not revisit older before the mapping: exercise stale MRU removal.
  select("$ echo split-call")
  local mapping = vim.fn.maparg(key, "n", false, true)
  assert(mapping.buffer == 1, "missing fallback split mapping")
  local before = vim.api.nvim_tabpage_list_wins(0)
  vim.api.nvim_feedkeys(vim.keycode(key), "mtx", false)
  local win = vim.api.nvim_get_current_win()
  assert(
    #vim.api.nvim_tabpage_list_wins(0) == #before + 1 and not vim.tbl_contains(before, win),
    "deleted MRU did not create a new split"
  )
  assert(
    vim.api.nvim_win_get_buf(win) == child and vim.api.nvim_win_get_cursor(win)[1] == 1,
    "deleted MRU lost child session selection"
  )
  local pos, anchor_pos = vim.api.nvim_win_get_position(win), vim.api.nvim_win_get_position(older)
  if key == "<C-w>v" then
    assert(
      pos[1] == anchor_pos[1] and vim.api.nvim_win_get_height(win) == vim.api.nvim_win_get_height(older),
      "deleted MRU did not split surviving normal window vertically"
    )
  else
    assert(
      pos[2] == anchor_pos[2] and vim.api.nvim_win_get_width(win) == vim.api.nvim_win_get_width(older),
      "deleted MRU did not split surviving normal window horizontally"
    )
  end
  assert(vim.api.nvim_win_get_buf(board_win) == board, "fallback replaced Guard")
  vim.api.nvim_win_close(win, true)
end

-- Enter keeps reusing the editing window rather than making another split.
vim.api.nvim_set_current_win(latest)
select("$ echo split-call")
local count = #vim.api.nvim_tabpage_list_wins(0)
vim.api.nvim_feedkeys(vim.keycode("<CR>"), "mtx", false)
assert(
  vim.api.nvim_get_current_win() == latest and #vim.api.nvim_tabpage_list_wins(0) == count,
  "Enter split or chose another window"
)
assert(
  vim.api.nvim_win_get_buf(latest) == child and vim.api.nvim_win_get_cursor(latest)[1] == 7,
  "Enter lost call inspection"
)
assert(vim.api.nvim_win_get_buf(board_win) == board, "Enter replaced Guard")
state.running[child] = nil
print("OK Guard split inspection")
