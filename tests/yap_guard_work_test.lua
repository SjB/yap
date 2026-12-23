local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
vim.o.columns = 200
local state = require("harness.state")
local guard = require("harness.ui.guard")
local work = require("harness.ui.work")
local fm = require("harness.model.frontmatter")

local function session(label, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = label })
  if parent then
    vim.b[buf].yap_subagent_parent = parent
    vim.b[buf].yap_subagent_id = label
    state.subagent_children[parent] = state.subagent_children[parent] or {}
    state.subagent_children[parent][label] = buf
    work.remember(buf, parent)
  end
  return buf
end
local a = session("work-alpha")
local b = session("work-beta")
local child = session("work-scout", b)
local nested = session("work-nested", child)
local function park(buf, id)
  state.pending_approvals[buf] = {
    id = id,
    tool = "bash",
    command = vim.json.encode({ command = "echo " .. id }),
    reason = id,
    ts = os.date("%Y-%m-%dT%H:%M:%S"),
  }
end
park(a, "review-alpha")
park(b, "review-beta")
park(child, "review-scout")
guard.toggle(a)
local board = guard.buf(a)
local win = vim.api.nvim_get_current_win()
local function row(needle)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find(needle, 1, true) then
      return i, line
    end
  end
end
local function select(needle)
  vim.api.nvim_win_set_cursor(win, { assert(row(needle), "missing row: " .. needle), 0 })
end
local function selected(needle)
  assert(vim.api.nvim_win_get_cursor(win)[1] == row(needle), "selection moved away from " .. needle)
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function roots()
  local out = {}
  local _, alpha = row("work-alpha")
  local title_byte = assert(alpha:find("work-alpha", 1, true))
  local title_col = vim.fn.strdisplaywidth(alpha:sub(1, title_byte - 1))
  for _, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    local byte = line:find("work%-[%w%-]+")
    if byte and vim.fn.strdisplaywidth(line:sub(1, byte - 1)) == title_col then
      out[#out + 1] = line
    end
  end
  return out
end
assert(not th.lines(board):find("Earlier subagents", 1, true), "loaded children must not form an Earlier group")
assert(#roots() == 2, "expected two global roots")
select("work-alpha")
local _, child_line = row("work-scout")
local _, nested_line = row("work-nested")
assert(nested_line, "missing expanded nested child:\n" .. th.lines(board))
assert(
  child_line:find("└─ " .. yap.config.icons.approval .. " work-scout", 1, true)
    and nested_line:find("  └─ " .. yap.config.icons.idle .. " work-nested", 1, true),
  "children are not nested real lines"
)
select("review-alpha")
key("]a")
selected("review-beta")
key("]a")
selected("review-scout")
key("[a")
selected("review-beta")
key("]r")
selected("work-alpha")
key("]r")
selected("work-beta")
key("[r")
selected("work-alpha")

-- Root expansion removes real lines, survives refresh and drawer reopening,
-- and stays local to this projection rather than hiding work in every drawer.
state.pending_approvals[b] = nil
guard.touch(b)
select("work-beta")
local expanded_count = vim.api.nvim_buf_line_count(board)
key("<Tab>")
assert(not row("review-beta") and not row("work-scout"), "collapsed root kept subtree lines")
assert(vim.api.nvim_buf_line_count(board) < expanded_count, "tree collapse used native folds instead of removing lines")
selected("work-beta")
guard.touch(b)
assert(not row("work-scout"), "refresh forgot collapse state")
guard.toggle(b) -- close A
guard.toggle(b) -- open independent B projection
assert(th.lines(guard.buf(b)):find("work-scout", 1, true), "A collapse hid child from independent B projection")
guard.toggle(b) -- close B
guard.toggle(a)
win = vim.api.nvim_get_current_win()
assert(not row("work-scout"), "reopen forgot collapse state")
select("work-alpha")
park(child, "hidden-incoming")
state.errors[child] = "hidden child update"
guard.touch(child)
selected("work-alpha")
assert(not row("hidden-incoming"), "collapsed subtree expanded on event")
select("work-beta")
key("<Tab>")
assert(row("hidden-incoming") and row("work-nested"), "Tab did not restore subtree")
key("za")
assert(not row("work-scout"), "za did not collapse session")
key("za")
assert(row("work-scout"), "za did not expand session")

-- New rows before a selected child must not change its identity or focus.
select("work-alpha")
key("<Tab>")
select("work-scout")
local old_line = row("work-scout")
state.errors[a] = "new alpha activity"
state.pending_approvals[a].command = vim.json.encode({ command = "echo review-alpha\necho inserted" })
park(b, "replacement-beta")
guard.touch(a)
selected("work-scout")
assert(row("work-scout") > old_line, "fixture did not insert rows before selection")
assert(vim.api.nvim_get_current_win() == win, "refresh stole focus")

-- r/d from A's drawer answer exactly the selected foreign approval.
local original_answer = yap.answer_approval
local answers = {}
yap.answer_approval = function(buf, approved, auto)
  answers[#answers + 1] = { buf, approved }
  return original_answer(buf, approved, auto)
end
select("replacement-beta")
key("r")
assert(#answers == 1 and answers[1][1] == b and answers[1][2] == true, "r answered wrong approval")
assert(state.pending_approvals[a] and state.pending_approvals[child], "r swept unrelated approvals")
select("hidden-incoming")
key("d")
assert(#answers == 2 and answers[2][1] == child and answers[2][2] == false, "d did not target child")
assert(state.pending_approvals[a] and not state.pending_approvals[child], "d changed wrong pending state")
select("work-beta")
key("r")
key("d")
assert(#answers == 2, "root action answered an approval")

-- Direct live/scratch keys route by the selected session, not invoking A.
require("harness.client.audit").tool_start(child, "echo child")
local original_live, original_scratch = yap.live, yap.scratch_toggle
local live_target, scratch_target
yap.live = function(buf)
  live_target = buf
end
yap.scratch_toggle = function(buf)
  scratch_target = buf
end
select("work-scout")
key("t")
key("s")
assert(live_target == child and scratch_target == child, "t/s used drawer owner instead of selected child")
yap.live, yap.scratch_toggle = original_live, original_scratch

park(b, "auto-beta")
park(child, "auto-child")
guard.touch(b)
select("auto-child")
key("a")
assert(
  state.auto_accept[b] == true and not state.auto_accept[a] and not state.auto_accept[child],
  "child a did not target owning root"
)
assert(
  not state.pending_approvals[b] and not state.pending_approvals[child],
  "a did not sweep selected owner's subtree"
)
assert(state.pending_approvals[a], "a swept unrelated root")
park(b, "keep-when-disabling")
guard.touch(b)
select("work-beta")
key("a")
assert(not state.auto_accept[b] and not state.auto_accept[a], "root a did not disable only selected owner")
assert(state.pending_approvals[b] and state.pending_approvals[a], "disabling auto-accept swept approvals")
yap.answer_approval = original_answer

-- History selection survives insertion, refresh and root collapse without folds.
state.pending_approvals[b] = nil
guard.touch(b)
guard.record_result(b, {
  id = "history-beta",
  tool = "bash",
  command = vim.json.encode({ command = "echo history && echo details" }),
  reason = "hidden-history-reason",
}, true)
guard.touch(b)
assert(row("Recent approvals · 1"), "B history heading must count the recorded decision")
assert(not row("Allowed  bash echo history"), "history must default hidden")
select("Recent approvals · 1")
key("<Tab>")
select("Allowed  bash echo history")
local selected_history = assert(row("Allowed  bash echo history"))
vim.api.nvim_win_set_cursor(win, { selected_history, 9 })
vim.cmd("split")
local other_win = vim.api.nvim_get_current_win()
assert(other_win ~= win and vim.api.nvim_win_get_buf(other_win) == board, "split did not share board")
vim.api.nvim_win_set_cursor(other_win, { assert(row("work-scout")), 5 })
vim.api.nvim_set_current_win(win)
guard.record_result(b, { tool = "write", command = '{"path":"/tmp/newer-history"}' }, false)
guard.touch(b)
selected("Allowed  bash echo history")
assert(row("Recent approvals · 2"), "history update did not refresh heading count")
assert(row("Allowed  bash echo history") == selected_history + 1, "fixture did not insert before history")
assert(vim.api.nvim_win_get_cursor(win)[2] == 9, "history refresh lost cursor column")
assert(
  vim.deep_equal(vim.api.nvim_win_get_cursor(other_win), { assert(row("work-scout")), 5 }),
  "history insertion changed another window's selection"
)
assert(not vim.wo[other_win].foldenable, "split enabled native history folds")
vim.api.nvim_win_close(other_win, true)
assert(vim.api.nvim_get_current_win() == win, "refresh changed active window")
local history_text = th.lines(board)
key("<Tab>")
key("za")
assert(th.lines(board) == history_text, "history Tab/za changed flat entries")
selected("Recent approvals")
assert(vim.api.nvim_win_get_cursor(win)[2] == 9, "history collapse changed cursor column")
assert(not vim.wo[win].foldenable, "history enabled native folds")
select("work-beta")
key("<Tab>")
assert(not row("Allowed  bash echo history") and not row("/tmp/newer-history"), "session collapse kept history")
guard.touch(b)
selected("work-beta")
key("<Tab>")
assert(row("Allowed  bash echo history") and row("/tmp/newer-history"), "reexpand lost history")
assert(not row("hidden-history-reason"), "reexpand exposed history reason")

-- Status-only events refresh work without a running-tool timer or explicit touch.
select("work-alpha")
state.steer[b] = "event-driven"
require("harness.util").redraw_status()
th.wait_until(function()
  return row("steer pending") ~= nil
end, "redraw_status did not refresh work", 2000, 10)
selected("work-alpha")
state.steer[b] = nil
require("harness.util").redraw_status()
th.wait_until(function()
  return row("steer pending") == nil
end, "redraw_status did not remove stale work", 2000, 10)
assert(not work.refresh_needed(), "idle fixture unexpectedly needs timed refresh")
-- Ages legitimately change the text at a wall-clock boundary; exclude them here.
for _, request in pairs(state.pending_approvals) do
  request.ts = ""
end
for _, history in pairs(state.settled_approvals) do
  for _, entry in ipairs(history) do
    entry.ts = ""
  end
end
guard.touch()
local idle_tick = vim.api.nvim_buf_get_changedtick(board)
guard.touch()
guard.touch()
require("harness.util").redraw_status()
vim.wait(200, function()
  return false
end, 10)
assert(vim.api.nvim_buf_get_changedtick(board) == idle_tick, "idle refresh rewrote unchanged board text")

-- All projections see newly loaded roots, but unloaded roots disappear.
select("work-alpha")
local extra = session("work-loaded-later")
guard.touch(extra)
selected("work-alpha")
assert(row("work-loaded-later") and #roots() == 3, "newly loaded root not projected")
local orphan = session("work-orphan", extra)
state.subagent_children[extra] = nil
vim.api.nvim_buf_delete(extra, { force = true, unload = true })
guard.touch()
selected("work-alpha")
assert(not row("work-loaded-later"), "unloaded root remains in live tree")
local _, orphan_line = row("work-orphan")
assert(
  orphan_line and orphan_line:match(" work%-orphan%s*$") and #roots() == 3,
  "loaded child without open parent did not become a root"
)
vim.api.nvim_buf_delete(orphan, { force = true })
guard.touch()
assert(#roots() == 2, "closed orphan root remains")

-- Finished unloaded children retain identity while their parent is open.
state.errors[child] = nil
state.subagent_children[child] = nil
vim.api.nvim_buf_delete(nested, { force = true })
state.subagent_children[b] = nil
select("work-scout")
vim.api.nvim_buf_delete(child, { force = true, unload = true })
guard.touch()
assert(row("work-scout"), "finished child disappeared while parent remains open")
selected("work-scout")
vim.api.nvim_buf_delete(child, { force = true })
guard.touch()
assert(not vim.api.nvim_buf_is_valid(child), "retained-row fixture must have a wiped child")
select("work-scout")
park(b, "retained-parent-approval")
guard.touch(b)
key("a")
assert(state.auto_accept[b] == true, "wiped child a did not enable its valid parent")
assert(not state.auto_accept[a] and not state.auto_accept[child], "wiped child a toggled an unrelated or invalid owner")
assert(not state.pending_approvals[b] and state.pending_approvals[a], "wiped child a swept the wrong approvals")
selected("work-scout")
key("a")
assert(
  not state.auto_accept[b] and not state.auto_accept[a] and not state.auto_accept[child],
  "wiped child a did not disable only its parent"
)
vim.api.nvim_buf_delete(b, { force = true })
guard.touch()
assert(not row("work-beta") and not row("work-scout"), "closed parent's retained subtree remains")
assert(#roots() == 1 and row("work-alpha"), "closing another root removed A")
-- A redraw preserves the exact cursor position within an approval's details.
select("review-alpha")
assert(row("echo inserted"), "multiline approval detail was lost")
local detail_line = assert(row("review-alpha")) + 1
vim.api.nvim_win_set_cursor(win, { detail_line, 3 })
state.steer[a] = "redraw detail selection"
guard.touch(a)
local cursor = vim.api.nvim_win_get_cursor(win)
assert(cursor[1] == detail_line and cursor[2] == 3, "refresh moved the cursor off approval detail")
print("OK guard work")
