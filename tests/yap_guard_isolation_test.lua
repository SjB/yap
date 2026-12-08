-- Guard state and boards are per session. There is no global auto-accept mode
-- or `A`/accept-All action: each owner gets its own board and `a` state.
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

-- Outside a Yap session toggle is a no-op.
vim.cmd("enew")
local outside = vim.api.nvim_get_current_buf()
local ok = pcall(guard.toggle)
assert(ok and vim.api.nvim_get_current_buf() == outside, "guard.toggle opened outside Yap")
vim.api.nvim_buf_delete(outside, { force = true })

vim.api.nvim_set_current_buf(a)
guard.toggle(a)
local board_a = guard.buf(a)
assert(board_a and vim.fn.bufname(board_a) ~= "Yap Guard", "A board name is not unique")
assert(vim.fn.bufname(board_a):find("Yap Guard", 1, true), "A board name is not recognizable")
assert(th.lines(board_a):find("only-a", 1, true), "A board lacks its approval")
assert(not th.lines(board_a):find("only-b", 1, true), "B approval leaked into A board")
local bar_a = bar_for(a)
assert(bar_a:find("alpha", 1, true), "winbar does not show owner description")
assert(not bar_a:find("accept All", 1, true), "global accept action remains in winbar")

-- `a` acts on the owner of the board, not on all parked sessions.
vim.api.nvim_feedkeys("a", "mtx", false)
assert(state.auto_accept[a] == true and state.auto_accept[b] ~= true, "auto-accept was not session-local")
assert(state.pending_approvals[a] == nil and state.pending_approvals[b] ~= nil, "a swept the wrong session")
local icon = yap.config.icons.auto_accept
assert(bar_for(a):find(icon .. " auto", 1, true), "auto indicator is missing or not text 'auto'")
assert(not bar_for(a):find("auto all", 1, true), "global auto indicator remains")
assert(not vim.fn.maparg("A", "n", false, true).buffer, "obsolete A mapping remains")

-- Open B at the same time and verify its board and counts remain independent.
guard.toggle(b)
local board_b = guard.buf(b)
assert(board_b ~= board_a, "simultaneous owners share a board buffer")
assert(th.lines(board_b):find("only-b", 1, true), "B board lacks its approval")
assert(not th.lines(board_b):find("only-a", 1, true), "A approval leaked into B board")
assert(bar_for(b):find("Parked 1", 1, true), "B count is not session-local")
assert(not bar_for(a):find("Parked 1", 1, true), "A count leaked after its sweep")

-- Both close independently, and the API remains owner-addressable.
guard.toggle(b)
guard.toggle(a)
assert(#vim.fn.win_findbuf(board_a) == 0 and #vim.fn.win_findbuf(board_b) == 0, "owner board did not close")
state.pending_approvals[b] = nil
print("OK guard isolation")
