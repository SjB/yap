-- yap-test: mock_approval_safe
-- `a` on the guard board toggles per-session auto-accept for the session under
-- the cursor: it sweeps that session's parked approval as Run, shows the mode
-- in the board's winbar, and (until toggled off) answers that session's
-- incoming approval requests Run immediately instead of parking them.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
-- The winbar drops its right-side counts when the description + counts cannot fit the
-- window (the description wins the space); widen the nominal width so the counts are
-- always rendered however long the description is.
vim.o.columns = 200
local state = require("harness.state")
local guard = require("harness.ui.guard")

local chat = yap.new()
require("harness.model.frontmatter").update(chat, { description = "Guard test session" })
vim.api.nvim_buf_set_lines(chat, -1, -1, false, { "try auto-accept" })

local function board_text()
  return th.lines(guard.buf(chat))
end

-- The counts and the auto-accept marker live in the board's winbar, which is a
-- `%!` expression rather than buffer text; call the renderer directly.
local function bar_text()
  return guard.winbar()
end

-- Park an approval with no backend so the `a` sweep clears it without
-- recording a settled row in the board history (which would pollute the later
-- real-turn assertions).
state.pending_approvals[chat] = {
  id = "sweep-me",
  tool = "bash",
  command = vim.json.encode({ command = "echo sweep" }),
  reason = "sweep me",
  ts = os.date("%Y-%m-%dT%H:%M:%S"),
}

guard.toggle()
local board = vim.api.nvim_get_current_buf()
assert(vim.fn.bufname(board):match("^Yap Guard"), "guard board did not open")
-- The description and the counts ride the window chrome, so the board window carries a
-- guard winbar and the shortcut line as its statusline.
local board_win = vim.api.nvim_get_current_win()
assert(vim.wo[board_win].winbar:find("guard'.winbar()", 1, true), "board window has no guard winbar")
assert(vim.wo[board_win].statusline:find("YapGuardKey", 1, true), "board window has no shortcut statusline")
local hints = vim.api.nvim_eval_statusline(vim.wo[board_win].statusline, { winid = board_win }).str
assert(hints:find("accept session", 1, true), "board shortcut labels are wrong: " .. hints)
assert(not hints:find("accept All", 1, true), "obsolete accept-All shortcut remains: " .. hints)
assert(bar_text():find("Guard test session", 1, true), "winbar missing description: " .. bar_text())
assert(bar_text():find("Parked 1", 1, true), "winbar missing parked count")
assert(not bar_text():find("auto", 1, true), "auto-accept marker shown while off")

-- `a` toggles on for the session under the cursor and sweeps its parked
-- approval; a per-session flag, so only this session's marker shows.
vim.api.nvim_feedkeys("a", "mtx", false)
assert(state.auto_accept[chat] == true, "`a` did not enable per-session auto-accept")
assert(state.pending_approvals[chat] == nil, "auto-accept did not sweep the parked approval")
local text = board_text()
assert(bar_text():find("auto", 1, true), "winbar missing auto-accept marker after toggle on")
assert(not text:find("sweep me", 1, true), "swept approval still listed: " .. text)

-- `a` toggles off and the marker leaves the winbar. With the swept approval
-- gone the board has no row for this session, so park a second approval
-- directly (no backend) and toggle on it: turning off must not sweep it.
state.pending_approvals[chat] = {
  id = "toggle-off",
  tool = "bash",
  command = vim.json.encode({ command = "echo off" }),
  reason = "toggle me off",
  ts = os.date("%Y-%m-%dT%H:%M:%S"),
}
guard.touch(chat)
vim.api.nvim_feedkeys("a", "mtx", false)
assert(not bar_text():find("auto", 1, true), "auto-accept marker shown while off")
assert(state.pending_approvals[chat] ~= nil, "toggling off swept a parked approval")

-- Back on for the live turn: an incoming approval is answered immediately.
vim.api.nvim_feedkeys("a", "mtx", false)
assert(state.auto_accept[chat] == true, "`a` did not re-enable per-session auto-accept")
guard.toggle() -- close
vim.api.nvim_set_current_buf(chat)
local session_bar = require("harness.ui.winbar").winbar(chat)
local icons = yap.config.icons
assert(session_bar:find("%#YapIslandIdle#", 1, true), "auto-accept should keep the session id")
assert(session_bar:find("%#YapGuardCapLeft#" .. icons.cap_l, 1, true), "auto-accept should tint the left cap")
assert(session_bar:find("%#YapGuardCapRight#" .. icons.cap_r, 1, true), "auto-accept should tint the right cap")
assert(session_bar:find("%#YapIdle#" .. icons.idle, 1, true), "auto-accept should not change the state cell")

yap.send(chat)
th.wait_until(function()
  return th.lines(chat):find("Approved and ran.", 1, true)
end, "turn did not complete after auto-accept")
assert(state.pending_approvals[chat] == nil, "auto-accept left the approval parked")
local transcript = th.lines(chat)
-- The tool region carries more than one event (`tool_program` lands after the
-- call finishes), so pick the decision by type instead of by position.
local decision
for _, ev in ipairs(th.events(transcript)) do
  if ev.type == "guard_decision" then
    decision = ev
  end
end
assert(decision and decision.outcome == "auto-approved" and decision.ts:match("Z$"))

-- The winbar still shows the mode is on after the live turn.
guard.toggle()
assert(bar_text():find("auto", 1, true), "winbar missing auto-accept marker after live turn")

guard.toggle() -- close
print("OK guard auto-accept")
