local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local guard = require("harness.ui.guard")
local work = require("harness.ui.work")
local state = require("harness.state")
local fm = require("harness.model.frontmatter")
vim.o.columns, vim.o.lines, vim.o.laststatus = 180, 60, 2

local function session(label, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = label })
  if parent then
    vim.b[buf].yap_agent = label
    vim.b[buf].yap_subagent_parent = parent
    work.remember(buf, parent)
  end
  return buf
end
local parent = session("earlier-parent-session")
state.running[parent] = { started_at = 100 }
local old = session("old", parent)
local selected = session("selected", parent)
local active = session("busy", parent)
local failed = session("fault", parent)
local approval = session("ask", parent)
for _, child in ipairs({ old, selected, active, failed, approval }) do
  state.awaiting[child] = true
end
state.running[active] = { started_at = 100 }
state.errors[failed] = "child failed"
state.pending_approvals[approval] = { id = "parked", tool = "bash", command = '{"command":"echo parked"}' }
guard.toggle(parent)
local board = guard.buf(parent)
local win = vim.api.nvim_get_current_win()
local function row(label)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(label, 1, true) then
      return i, line
    end
  end
end
local function select(label, col)
  vim.api.nvim_win_set_cursor(win, { assert(row(label), "missing " .. label .. "\n" .. th.lines(board)), col or 0 })
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
assert(row("old") and row("selected"), "current-turn finished children were hidden")
assert(not row("Earlier subagents"), "current-turn completion created an Earlier group")
state.running[parent] = nil
guard.touch()
assert(row("old") and not row("Earlier subagents"), "parent completion aged its current children")

-- Keep a child selected while a new parent turn ages its siblings.
select("selected", 3)
state.running[parent] = { started_at = 200 }
guard.touch()
assert(not row("old"), "previous-turn child remained outside the collapsed Earlier group")
assert(row("Earlier subagents · 1"), "Earlier count included a selected or attention-needed child")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), { assert(row("selected")), 3 }), "aging moved selected child")
for _, label in ipairs({ "busy", "fault", "ask", "echo parked" }) do
  assert(row(label), "Earlier group hid attention-needed work: " .. label)
end
for _ = 1, 3 do
  guard.touch()
  assert(row("selected") and row("Earlier subagents · 1"), "refresh prematurely grouped selected child")
end
select("earlier-parent-session")
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = board })
th.wait_until(function()
  return row("Earlier subagents · 2") ~= nil and row("selected") == nil
end, "selected child did not join Earlier after cursor left", 2000, 10)

local current = session("now", parent)
state.running[current] = { started_at = 200 }
guard.touch()
assert(row("now"), "new current-turn child is missing")
state.running[current] = nil
state.awaiting[current] = true
guard.touch()
assert(row("now") and row("Earlier subagents · 2"), "current completion was grouped with previous turns")

local function check_group(expanded)
  local line, text = row("Earlier subagents · 2")
  assert(line and text:find(expanded and "▾ Earlier" or "▸ Earlier", 1, true), "wrong Earlier disclosure")
  assert(not vim.wo[win].foldenable and vim.fn.foldclosed(line) == -1, "Earlier used native folds")
  local marks = vim.api.nvim_buf_get_extmarks(
    board, vim.api.nvim_create_namespace("yap.guard.hl"), { line - 1, 0 }, { line - 1, -1 }, { details = true }
  )
  local muted = false
  for _, mark in ipairs(marks) do
    local detail = mark[4]
    assert(not detail.sign_text and not detail.line_hl_group, "Earlier has a sign or line background")
    if detail.hl_group == "YapGuardHistory" then
      muted = true
      assert(mark[3] == 0 and detail.end_col == #text, "muted highlight misses part of Earlier row")
    end
  end
  assert(muted, "Earlier row does not use YapGuardHistory")
  local hl = vim.api.nvim_get_hl(0, { name = "YapGuardHistory", link = false })
  local comment = vim.api.nvim_get_hl(0, { name = "Comment", link = false })
  assert(hl.fg == comment.fg and not hl.bg and not hl.bold and not hl.italic, "Earlier is not plain muted text")
end
check_group(false)
select("Earlier subagents · 2")
local collapsed_lines = vim.api.nvim_buf_line_count(board)
key("<Tab>")
check_group(true)
assert(row("old") and row("selected"), "Tab did not reveal previous-turn children")
assert(vim.api.nvim_buf_line_count(board) == collapsed_lines + 2, "Earlier expansion did not insert ordinary rows")
for _ = 1, 3 do
  guard.touch()
  check_group(true)
  assert(row("old") and row("selected"), "refresh lost Earlier expansion")
end
vim.api.nvim_exec_autocmds("ColorScheme", { pattern = "default" })
check_group(true)
key("za")
check_group(false)
assert(not row("old") and not row("selected"), "za did not collapse Earlier children")
key("za")
check_group(true)
assert(row("old") and row("selected"), "za did not expand Earlier children")
print("OK Guard earlier subagents grouping, attention, styling and selection deferral")
