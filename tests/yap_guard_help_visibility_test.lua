local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local audit = require("harness.client.audit")
local state = require("harness.state")
local fm = require("harness.model.frontmatter")
vim.o.columns = 200
vim.o.lines = 60
vim.o.laststatus = 2
vim.o.hidden = true

local function session(label, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = label })
  if parent then
    vim.b[buf].yap_subagent_parent = parent
    require("harness.ui.work").remember(buf, parent)
  end
  return buf
end
local root = session("visibility-root")
local child = session("visibility-child", root)
local other = session("visibility-other")
-- A nonzero left edge detects help accidentally anchored to the editor/cursor.
vim.cmd("belowright vnew")
local editing = vim.api.nvim_get_current_win()
local scratch = vim.api.nvim_get_current_buf()
local tab = vim.api.nvim_get_current_tabpage()
guard.toggle(root)
local board = guard.buf(root)
local win = vim.api.nvim_get_current_win()
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function row(label)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(label, 1, true) then
      return i, line
    end
  end
  error("missing row: " .. label .. "\n" .. th.lines(board))
end
local function row_text(label)
  local _, text = row(label)
  return text
end
local function select(label, col)
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { row(label), col or 0 })
end
local function selected(label, col)
  local cursor = vim.api.nvim_win_get_cursor(win)
  assert(cursor[1] == row(label) and cursor[2] == (col or 0), "refresh lost selected row/column: " .. label)
end
local function floats()
  local result = {}
  for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(candidate).relative ~= "" then
      result[#result + 1] = candidate
    end
  end
  return result
end

select("visibility-other", 4)
key("?")
local popup = assert(floats()[1], "? did not open help")
local help_buf = vim.api.nvim_win_get_buf(popup)
local help_text = th.lines(help_buf)
local function same_help()
  assert(#floats() == 1 and floats()[1] == popup, "refresh closed or replaced help float")
  assert(
    vim.api.nvim_win_get_buf(popup) == help_buf and th.lines(help_buf) == help_text,
    "refresh replaced help buffer"
  )
  local config = vim.api.nvim_win_get_config(popup)
  assert(config.focusable == false, "help is focusable")
  local position = vim.api.nvim_win_get_position(win)
  assert(config.relative == "editor" and config.col == position[2], "help is not aligned with Guard's left edge")
  assert(config.row + config.height + 2 <= position[1], "help overlaps Guard instead of sitting above it")
  assert(vim.api.nvim_get_current_win() == win and vim.api.nvim_get_current_buf() == board, "help took focus")
end
same_help()
-- A tall Guard leaves too little room above it: use a complete overlay instead.
local guard_height = vim.api.nvim_win_get_height(win)
vim.api.nvim_win_set_height(win, vim.o.lines - 6)
vim.api.nvim_exec_autocmds("WinResized", {})
local tight = vim.api.nvim_win_get_config(popup)
assert(tight.height == vim.api.nvim_buf_line_count(help_buf), "help collapsed to its first heading")
assert(tight.row + tight.height + 2 <= vim.o.lines - vim.o.cmdheight, "help extends below the screen")
assert(vim.api.nvim_get_current_win() == win, "help fallback stole focus")
vim.api.nvim_win_set_height(win, guard_height)
vim.api.nvim_exec_autocmds("WinResized", {})
same_help()
assert(vim.api.nvim_win_get_position(win)[2] > 0, "help anchor fixture needs an offset Guard")
for _, columns in ipairs({ 220, 180, 200 }) do
  vim.o.columns = columns
  vim.api.nvim_exec_autocmds("VimResized", {})
  guard.touch()
  same_help()
end
vim.api.nvim_win_set_height(win, 12)
vim.api.nvim_exec_autocmds("WinResized", {})
same_help()
key("<Esc>")
assert(not vim.api.nvim_win_is_valid(popup) and #floats() == 0, "Esc did not dismiss help")
assert(vim.api.nvim_get_current_win() == win and vim.api.nvim_win_get_buf(win) == board, "Esc closed or left Guard")
key("?")
popup = assert(floats()[1], "? did not reopen help after Esc")
help_buf = vim.api.nvim_win_get_buf(popup)
help_text = th.lines(help_buf)
same_help()

-- Insert new rows above the selection, rather than only refreshing unchanged text.
local old_line = row("visibility-other")
state.pending_approvals[root] =
  { id = "help-insert", tool = "bash", command = '{"command":"echo help"}', reason = "help insertion" }
guard.touch()
assert(row("visibility-other") > old_line, "approval did not insert rows above selection")
selected("visibility-other", 4)
same_help()
state.running[child] = { started_at = vim.uv.now() - 65000 }
audit.tool_start(child, "echo help activity")
state.steer[child] = "next instruction"
guard.touch()
assert(row_text("visibility-child"):find("steer pending", 1, true), "activity refresh did not change board")
selected("visibility-other", 4)
same_help()

-- Observe a real timer tick after draining the coalesced window refresh.
vim.wait(200, function()
  return false
end, 20)
local original_touch = guard.touch
local ticks = 0
guard.touch = function(...)
  ticks = ticks + 1
  return original_touch(...)
end
local ok, err = pcall(function()
  th.wait_until(function()
    return ticks > 0
  end, "running session did not trigger timer refresh", 2500, 20)
  same_help()
  selected("visibility-other", 4)
end)
guard.touch = original_touch
assert(ok, err)
key("k")
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = board })
assert(vim.api.nvim_win_get_cursor(win)[1] ~= row("visibility-other"), "help blocked movement")
same_help()
key("?")
assert(not vim.api.nvim_win_is_valid(popup) and #floats() == 0, "? did not dismiss help")
key("?")
popup = assert(floats()[1], "? did not reopen help")
vim.api.nvim_set_current_win(editing)
assert(not vim.api.nvim_win_is_valid(popup), "BufLeave did not dismiss help")
state.pending_approvals[root] = nil
state.running[child] = nil
state.steer[child] = nil
guard.touch()

local function visible(label)
  local line, text = row(label)
  local marks = vim.api.nvim_buf_get_extmarks(
    board,
    vim.api.nvim_create_namespace("yap.guard.hl"),
    { line - 1, 0 },
    { line - 1, -1 },
    { details = true }
  )
  local accented = false
  for _, mark in ipairs(marks) do
    local detail = mark[4]
    assert(not detail.sign_text, "visibility must not emit a sign")
    if detail.hl_group == "YapGuardVisible" then
      local title = assert(text:find(label, 1, true)) - 1
      assert(mark[3] > 0 and mark[3] <= title, "visibility highlight overlaps status or misses title")
      assert(detail.end_row == line - 1 and detail.end_col >= title + #label, "visibility highlight misses title")
      accented = true
    end
  end
  assert(not text:find("●", 1, true), "visibility dot leaked into row text")
  assert(vim.wo[win].signcolumn == "no", "Guard reserves a sign column")
  local hl = vim.api.nvim_get_hl(0, { name = "YapGuardVisible", link = false })
  assert(hl.bold and hl.fg, "visible title must be bold with an accent foreground")
  return accented
end
local function visibility(r, c, o)
  th.wait_until(function()
    return visible("visibility-root") == r and visible("visibility-child") == c and visible("visibility-other") == o
  end, "wrong visibility title highlights: " .. th.lines(board), 2000, 20)
  selected("visibility-other", 4)
end
select("visibility-other", 4)
guard.touch()
assert(not th.lines(board):find("Earlier subagents", 1, true), "loaded children must not form an Earlier group")
select("visibility-other", 4)
visibility(false, false, false)
vim.api.nvim_win_set_buf(editing, root)
visibility(true, false, false)
assert(not row_text("visibility-root"):find(" · visible", 1, true), "visibility must not widen the state column")
vim.api.nvim_win_set_buf(editing, child)
visibility(false, true, false)
assert(not row_text("visibility-child"):find(" · visible", 1, true), "visibility must not add row text")

-- A parent's inherited approval status must not inherit the child's visibility.
state.pending_approvals[child] = { id = "visible-child", tool = "bash", command = '{"command":"echo child"}' }
guard.touch()
visibility(false, true, false)
assert(
  row_text("visibility-root"):find(yap.config.icons.approval, 1, true) == 1,
  "parent did not aggregate child's approval glyph"
)
assert(not row_text("visibility-root"):find("Needs you", 1, true), "approval state must remain glyph-only")
state.pending_approvals[child] = nil
guard.touch()

-- Owner-linked auxiliary windows do not count as transcript windows.
select("visibility-child")
vim.api.nvim_win_set_buf(editing, scratch)
key("t")
local tail_win = vim.api.nvim_get_current_win()
assert(vim.api.nvim_get_current_buf() == yap.tail_buffer(child), "test did not open child's tail")
select("visibility-other", 4)
visibility(false, false, false)
vim.api.nvim_win_close(tail_win, true)
select("visibility-child")
key("s")
local scratch_win = vim.api.nvim_get_current_win()
assert(vim.api.nvim_get_current_buf() == vim.b[child].yap_scratch, "test did not open child's scratch")
select("visibility-other", 4)
visibility(false, false, false)
vim.api.nvim_win_close(scratch_win, true)

-- A transcript in a float or another tab does not mark the current tab.
local transcript_float =
  vim.api.nvim_open_win(root, false, { relative = "editor", row = 1, col = 1, width = 30, height = 5 })
visibility(false, false, false)
vim.api.nvim_win_close(transcript_float, true)
vim.cmd("tabnew")
local other_tab = vim.api.nvim_get_current_tabpage()
vim.api.nvim_set_current_buf(other)
vim.api.nvim_set_current_tabpage(tab)
visibility(false, false, false)
-- Show the same board in the other tab to exercise TabEnter in both directions.
vim.api.nvim_set_current_tabpage(other_tab)
vim.cmd("belowright split")
local other_board_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(other_board_win, board)
th.wait_until(function()
  return visible("visibility-other")
end, "TabEnter did not mark other-tab transcript", 2000, 20)
assert(not visible("visibility-root") and not visible("visibility-child"), "TabEnter marked hidden transcripts")
vim.api.nvim_set_current_tabpage(tab)
visibility(false, false, false)

-- Closing a displayed transcript clears its highlight without touching Guard selection.
vim.api.nvim_set_current_win(editing)
vim.cmd("belowright split")
local transcript_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(transcript_win, root)
select("visibility-other", 4)
visibility(true, false, false)
vim.api.nvim_win_close(transcript_win, true)
visibility(false, false, false)
print("OK Guard help lifetime and transcript visibility")
