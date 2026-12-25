local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })

local function park(buf, id, tool, command, reason, secs)
  state.running[buf] = {}
  state.pending_approvals[buf] = {
    id = id,
    tool = tool,
    command = vim.json.encode(command),
    reason = reason,
    ts = os.date("%Y-%m-%dT%H:%M:%S", os.time() + (secs or 0)),
  }
end

-- One parked bash approval (older) and one parked write approval (newer),
-- across two sessions so both stay parked at once.
park(a, "p1", "bash", { command = "rm -rf /tmp/x && echo done" }, "sudo", 1)
park(b, "p2", "write", { path = "~/.ssh/id_rsa" }, "writes a secret path", 2)

guard.toggle(a)
local board = vim.api.nvim_get_current_buf()
assert(vim.fn.bufname(board):match("^Yap Board"), "board did not open")

local lines = vim.api.nvim_buf_get_lines(board, 0, -1, false)

-- Compact approvals share the session row; operators are not split into extra rows.
local cmd_line
for i, line in ipairs(lines) do
  if line:find("$ rm -rf /tmp/x && echo done", 1, true) then
    cmd_line = i
  end
end
assert(cmd_line, "bash activity missing its compact command")
assert(vim.api.nvim_buf_line_count(board) >= 2, "missing session rows")
vim.api.nvim_win_set_cursor(0, { cmd_line, 0 })
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
local command_detail = cmd_line + 1
assert(
  vim.api
    .nvim_buf_get_lines(board, command_detail - 1, command_detail, false)[1]
    :find("$ rm -rf /tmp/x && echo done", 1, true),
  "expanded command must preserve operators on the original raw line"
)

-- Tree roots group sessions without adding horizontal separators.
local sep = 0
for _, l in ipairs(lines) do
  if l == "---" or l:match("^%s*──+") then
    sep = sep + 1
  end
end
assert(sep == 0, "tree board contains a separator")

-- The parent session row supplies identity; pending targets have no ID chips.
local chips = 0
for _, l in ipairs(lines) do
  if l:match("%[%d+%-%d+%]") then
    chips = chips + 1
  end
end
assert(chips == 2, "pending rows duplicate session identity in chips: " .. chips)

-- Prompt is muted, command bright — the same split the tail uses.
local ns = vim.api.nvim_get_namespaces()["yap.guard.hl"]
assert(ns, "guard highlight namespace missing")
local function groups_on(line)
  local row = line - 1
  local text = vim.api.nvim_buf_get_lines(board, row, row + 1, false)[1] or ""
  local groups = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(board, ns, { row, 0 }, { row, #text }, { details = true })) do
    if m[4] and m[4].hl_group then
      groups[m[4].hl_group] = true
    end
  end
  return groups
end
assert(groups_on(command_detail).YapGuardPrompt, "bash `$ ` prompt should be muted")
assert(groups_on(command_detail).YapGuardCommand, "bash command should be bright")
guard.toggle(b) -- close the visible A projection, regardless of invoking owner
guard.toggle(b) -- open B
board = guard.buf(b)
local write_line
for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
  if line:find("write ~/.ssh", 1, true) then
    write_line = i
  end
end
assert(write_line, "write detail missing")
assert(th.lines(board):find("write ~/.ssh", 1, true), "write entry missing its tool-name prompt")
vim.api.nvim_win_set_cursor(0, { write_line, 0 })
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
write_line = write_line + 1
assert(groups_on(write_line).YapGuardPrompt, "write tool-name prompt should be muted")
assert(groups_on(write_line).YapGuardCommand, "write path should be bright")

guard.toggle(b) -- close
state.pending_approvals[a] = nil
state.pending_approvals[b] = nil
state.running[a] = nil
state.running[b] = nil
print("OK guard separator")
