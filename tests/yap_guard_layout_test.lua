-- The board is two zones: parked approvals (the inbox, always visible) and a
-- single collapsible history appendix. No full-width rules anywhere; a blank
-- line separates the inbox from the appendix, and the appendix groups settled
-- rows under plain session titles.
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

-- No rule separators anywhere (the old dual-rule layout is gone).
for i, l in ipairs(lines) do
  assert(l:gsub("─", "") ~= "" or l == "", "unexpected rule separator on line " .. i)
end

-- The pending approval carries its session as a [id] chip.
local park_line = lines[park]
assert(park_line:match("%[%d+%-%d+%]"), "pending row missing its session chip: " .. park_line)

-- The history appendix is a single fold; the pending zone is not folded.
local header = vim.fn.foldclosed(hist)
assert(header ~= -1, "history appendix should be folded")
assert(vim.fn.foldclosed(park) == -1, "pending approval should not fold")
assert(vim.fn.foldclosed(cmd) == -1, "pending detail should not fold")

-- The folded header is a clean label: chevron + "History (1)", no leaked rows.
local ft = vim.fn.foldtextresult(header)
assert(ft:find("History (1)", 1, true), "fold text should be a clean History label: " .. ft)
assert(not ft:find("hist%-b", 1, true), "fold text leaks a history row: " .. ft)

-- Expanding shows the session title above its settled row.
vim.api.nvim_win_set_cursor(0, { header, 0 })
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
assert(vim.fn.foldclosed(header) == -1, "appendix did not expand")
local title_line = hist - 1
assert(
  lines[title_line] ~= "" and not lines[title_line]:find("hist%-b", 1, true),
  "no session title above the history row"
)

guard.toggle() -- close
state.pending_approvals[a] = nil
state.running[a] = nil
print("OK guard layout")
