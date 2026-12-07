-- Two sections render with a full-width rule between them (outside the folds)
-- so collapsed sections stay visually separated, and a folded history-only
-- section names its newest command in its fold text.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })

-- Session A parks one bash approval; session B carries a single settled row.
state.running[a] = {}
state.pending_approvals[a] = {
  id = "p1",
  tool = "bash",
  command = vim.json.encode({ command = "rm -rf /tmp/x" }),
  reason = "park-a",
  ts = os.date("%Y-%m-%dT%H:%M:%S"),
}
guard.record_result(b, {
  id = "h1",
  tool = "bash",
  command = '{"command":"echo one"}',
  reason = "hist-b",
}, true)

vim.api.nvim_set_current_buf(a)
guard.toggle()
local board = vim.api.nvim_get_current_buf()
assert(vim.fn.bufname(board) == "Yap Guard", "board did not open")

local lines = vim.api.nvim_buf_get_lines(board, 0, -1, false)

local function line_of(reason)
  for i, l in ipairs(lines) do
    if l:find(reason, 1, true) then
      return i
    end
  end
  return nil
end

local park = line_of("park-a")
local cmd = line_of("$ rm -rf")
local hist = line_of("hist-b")
assert(park and cmd and hist, "expected rows missing")

-- The history-only section folds to its header.
local header = vim.fn.foldclosed(hist)
assert(header ~= -1, "history-only section should be folded")

-- A full-width rule separates the two sections and sits outside the folds.
local rule_line
for i, l in ipairs(lines) do
  if l ~= "" and l:gsub("─", "") == "" and i > cmd and i < header then
    rule_line = i
  end
end
assert(rule_line, "no session-boundary rule between sections")
assert(vim.fn.foldclosed(rule_line) == -1, "session rule should sit outside the folds")

-- The folded header names its newest command.
local ft = vim.fn.foldtextresult(header)
assert(ft:find("$ echo one", 1, true), "fold text should name the newest command: " .. ft)

guard.toggle() -- close
state.pending_approvals[a] = nil
state.running[a] = nil
print("OK guard layout")
