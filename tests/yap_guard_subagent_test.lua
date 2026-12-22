local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
vim.o.columns = 200
local state = require("harness.state")
local guard = require("harness.ui.guard")

local parent = yap.new({ provider = "mock", model = "m1" })
local parent_path = vim.b[parent].yap_path
local child_path = vim.fn.fnamemodify(parent_path, ":h") .. "-sub/session.md"
local child = yap.new({ hidden = true, path = child_path, agent = "scout", system = "Scout", tools = { "read" } })
vim.b[child].yap_subagent_parent = parent
state.subagent_children[parent] = { child = child }

local function park(buf, id, tool, command, reason)
  state.pending_approvals[buf] = {
    id = id,
    tool = tool,
    command = vim.json.encode({ command = command }),
    reason = reason,
    ts = os.date("%Y-%m-%dT%H:%M:%S"),
  }
end

park(parent, "own-1", "bash", "echo own", "own-review")
park(child, "sub-1", "bash", "rm -rf /", "subagent review")

guard.toggle(parent)
local board = vim.api.nvim_get_current_buf()
assert(board == guard.buf(parent), "parent board did not open")
assert(guard.buf(child) == board, "subagent does not share the parent's board")
local lines = vim.api.nvim_buf_get_lines(board, 0, -1, false)
local text = table.concat(lines, "\n")
assert(text:find("$ echo own", 1, true), "own approval missing from parent board")
assert(text:find("$ rm -rf /", 1, true), "subagent approval missing from parent board: " .. text)
assert(not text:find("%[%d+%-%d+%-sub%]"), "subagent approval has a redundant [id] chip: " .. text)
local function line_of(needle)
  for i, l in ipairs(lines) do
    if l:find(needle, 1, true) then
      return i
    end
  end
end
assert(line_of("$ echo own") < line_of("$ rm -rf /"), "subagent row did not follow the owner's row")

-- The board winbar counts both parked approvals.
local function bar_text()
  return guard.winbar()
end
assert(bar_text():find("Parked 2", 1, true), "board winbar did not count both approvals: " .. bar_text())

-- `a` on the parent board sweeps the owner's and the subagent's approvals.
vim.api.nvim_feedkeys("a", "mtx", false)
assert(state.auto_accept[parent] == true, "parent auto-accept not enabled")
assert(state.pending_approvals[parent] == nil, "parent `a` did not sweep its own approval")
assert(state.pending_approvals[child] == nil, "parent `a` did not sweep the subagent approval")
local swept = th.lines(board)
assert(not swept:find("$ echo own", 1, true), "own approval still listed after sweep")
assert(not swept:find("$ rm -rf /", 1, true), "subagent approval still listed after sweep")

-- A subagent's settled decision lands in the parent board's history.
guard.record_result(
  child,
  { id = "r1", tool = "bash", command = '{"command":"echo sub"}', reason = "sub-history" },
  true
)
guard.touch(parent)
assert(th.lines(board):find("sub-history", 1, true), "subagent decision missing from parent history")

guard.toggle(parent) -- close
state.auto_accept[parent] = nil
print("OK guard subagent")
