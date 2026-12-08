-- The guard board's inbox presents each parked approval like the live tail: a
-- muted prompt (`$ ` for bash, the tool name otherwise) and a bright command,
-- and the session as a compact [id] chip. A muted `---` rule separates
-- consecutive approvals; the old full-width box-drawing rules are gone.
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

guard.toggle()
local board = vim.api.nvim_get_current_buf()
assert(vim.fn.bufname(board) == "Yap Guard", "board did not open")

local lines = vim.api.nvim_buf_get_lines(board, 0, -1, false)

-- The bash entry renders the tail's `$ command` header (plus its operator
-- continuation); the write entry uses the tool name as its muted prompt.
local cmd_line, cont_line, write_line
for i, l in ipairs(lines) do
  if l:find("$ rm -rf", 1, true) then
    cmd_line = i
  elseif l:find("&& echo done", 1, true) then
    cont_line = i
  elseif l:find("write ~/.ssh", 1, true) then
    write_line = i
  end
end
assert(cmd_line, "bash entry missing its `$ command` header")
assert(cont_line == cmd_line + 1, "command continuation not directly under the header")
assert(write_line, "write entry missing its tool-name prompt")

-- A muted `---` rule separates the two parked approvals; no full-width
-- box-drawing rules remain.
local sep = 0
for i, l in ipairs(lines) do
  if l == "---" then
    sep = sep + 1
  end
  assert(l:gsub("─", "") ~= "" or l == "", "unexpected full-width rule separator on line " .. i)
end
assert(sep == 1, "expected one `---` separator between parked approvals, got " .. sep)

-- Each parked summary carries its session as a [id] chip.
local chips = 0
for _, l in ipairs(lines) do
  if l:match("%[%d+%-%d+%]") then
    chips = chips + 1
  end
end
assert(chips == 2, "expected two parked rows with session chips, got " .. chips)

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
assert(groups_on(cmd_line).YapGuardPrompt, "bash `$ ` prompt should be muted")
assert(groups_on(cmd_line).YapGuardCommand, "bash command should be bright")
assert(groups_on(write_line).YapGuardPrompt, "write tool-name prompt should be muted")
assert(groups_on(write_line).YapGuardCommand, "write path should be bright")

guard.toggle() -- close
state.pending_approvals[a] = nil
state.pending_approvals[b] = nil
state.running[a] = nil
state.running[b] = nil
print("OK guard separator")
