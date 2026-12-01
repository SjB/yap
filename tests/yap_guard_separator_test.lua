-- The guard board presents each entry's payload like the live tail: a muted
-- prompt (`$ ` for bash, the tool name otherwise), a bright command, and a
-- full-width `─` rule separating consecutive entries inside a section.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")

local a = yap.new({ provider = "mock", model = "m1" })

-- One parked bash approval and one settled write decision, both in the same
-- session, so the two entries render back to back under one section header.
state.running[a] = {}
state.pending_approvals[a] = {
  id = "p1",
  tool = "bash",
  command = vim.json.encode({ command = "rm -rf /tmp/x && echo done" }),
  reason = "sudo",
  ts = os.date("%Y-%m-%dT%H:%M:%S"),
}
guard.record_result(a, {
  id = "h1",
  tool = "write",
  command = vim.json.encode({ path = "~/.ssh/id_rsa" }),
  reason = "writes a secret path",
}, true)

guard.toggle()
local board = vim.api.nvim_get_current_buf()
assert(vim.fn.bufname(board) == "Yap Guard", "board did not open")

local lines = vim.api.nvim_buf_get_lines(board, 0, -1, false)

-- The bash entry renders the tail's `$ command` header (plus its operator
-- continuation); the write entry uses the tool name as its muted prompt.
local cmd_line, cont_line, write_line, rule_line
for i, l in ipairs(lines) do
  if l:find("$ rm -rf", 1, true) then
    cmd_line = i
  elseif l:find("&& echo done", 1, true) then
    cont_line = i
  elseif l:find("write ~/.ssh", 1, true) then
    write_line = i
  elseif l ~= "" and l:gsub("─", "") == "" then
    rule_line = i
  end
end
assert(cmd_line, "bash entry missing its `$ command` header")
assert(cont_line == cmd_line + 1, "command continuation not directly under the header")
assert(write_line, "write entry missing its tool-name prompt")
assert(rule_line, "no rule separator between entries")
-- The rule is preceded by a blank line, like the tail's command separator.
assert(lines[rule_line - 1] == "", "missing blank line before the rule separator")
-- The rule separates the two entries: it sits between their detail lines.
assert(rule_line > cmd_line and rule_line < write_line, "rule not between the two entries")

-- Prompt is muted, command bright, rule muted — the same split the tail uses.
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
assert(groups_on(rule_line).YapGuardRule, "rule separator should carry YapGuardRule")

guard.toggle() -- close
state.pending_approvals[a] = nil
state.running[a] = nil
print("OK guard separator")
