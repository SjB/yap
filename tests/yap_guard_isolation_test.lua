local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
vim.o.columns = 200
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })
local frontmatter = require("harness.model.frontmatter")
frontmatter.update(a, { description = "alpha" })
frontmatter.update(b, { description = "beta" })

local function bar_for(owner)
  return vim.api.nvim_win_call(vim.fn.win_findbuf(guard.buf(owner))[1], guard.winbar)
end

local function park(buf, id, reason)
  state.pending_approvals[buf] = {
    id = id,
    tool = "bash",
    command = vim.json.encode({ command = "echo " .. id }),
    reason = reason,
    ts = os.date("%Y-%m-%dT%H:%M:%S"),
  }
end
park(a, "ga", "only-a")
park(b, "gb", "only-b")

-- Outside a Yap session the global shortcut opens and closes the overview.
vim.cmd("enew")
local outside = vim.api.nvim_get_current_buf()
local outside_win = vim.api.nvim_get_current_win()
vim.api.nvim_feedkeys(vim.keycode(yap.config.keymaps.guard), "mtx", false)
assert(vim.api.nvim_get_current_buf() == guard.buf(a), "global shortcut did not open Guard outside Yap")
assert(th.lines(guard.buf(a)):find("echo gb", 1, true), "outside Guard lacks other session")
vim.api.nvim_set_current_win(outside_win)
vim.api.nvim_feedkeys(vim.keycode(yap.config.keymaps.guard), "mtx", false)
assert(vim.api.nvim_get_current_win() == outside_win, "closing Guard did not return to invoking window")
assert(vim.api.nvim_get_current_buf() == outside, "closing Guard replaced editing buffer")
vim.api.nvim_buf_delete(outside, { force = true })

vim.api.nvim_set_current_buf(a)
guard.toggle(a)
local board_a = guard.buf(a)
assert(board_a and vim.fn.bufname(board_a) ~= "Yap Guard", "A board name is not unique")
assert(vim.fn.bufname(board_a):find("Yap Guard", 1, true), "A board name is not recognizable")
assert(th.lines(board_a):find("echo ga", 1, true), "A board lacks its approval")
assert(th.lines(board_a):find("echo gb", 1, true), "global A board lacks B approval")
assert(bar_for(a):find("Parked 2", 1, true), "global parked count missing")
local bar_a = bar_for(a)
local path = require("harness.path")
assert(bar_a:find(path.session_name(path.session_path(a)), 1, true), "winbar lacks selected session ID")
assert(not bar_a:find("alpha", 1, true), "winbar repeats session description")
assert(not bar_a:find("accept All", 1, true), "global accept action remains in winbar")

-- Initial selection is A: `a` acts on that row, not all parked sessions.
vim.api.nvim_feedkeys("a", "mtx", false)
assert(state.auto_accept[a] == true and state.auto_accept[b] ~= true, "auto-accept was not session-local")
assert(state.pending_approvals[a] == nil and state.pending_approvals[b] ~= nil, "a swept the wrong session")
local icon = yap.config.icons.auto_accept
assert(bar_for(a):find(icon .. " auto", 1, true), "auto indicator is missing or not text 'auto'")
assert(not bar_for(a):find("auto all", 1, true), "global auto indicator remains")
assert(not vim.fn.maparg("A", "n", false, true).buffer, "obsolete A mapping remains")

-- Same-tab toggles close the visible board even when invoked for another owner.
guard.toggle(b)
assert(#vim.fn.win_findbuf(board_a) == 0, "foreign owner toggle left A visible")
guard.toggle(b)
local board_b = guard.buf(b)
assert(board_b ~= board_a, "different owners share a board buffer")
assert(th.lines(board_b):find("echo gb", 1, true), "B board lacks its approval")
assert(not th.lines(board_b):find("echo ga", 1, true), "swept A approval remains in B board")
assert(bar_for(b):find("Parked 1", 1, true), "B global count is incorrect")
assert(
  vim.api.nvim_buf_is_valid(board_a) and #vim.fn.win_findbuf(board_a) == 0,
  "hidden A board was deleted or reopened"
)

-- The API remains owner-addressable even while both persistent buffers are hidden.
guard.toggle(a)
assert(#vim.fn.win_findbuf(board_a) == 0 and #vim.fn.win_findbuf(board_b) == 0, "owner board did not close")
state.pending_approvals[b] = nil
print("OK guard isolation")
