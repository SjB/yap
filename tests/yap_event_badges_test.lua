-- Parser/fold badge coverage for session events: the parser still attaches a
-- cost override and a stop marker to their assistant fold, and neither is a
-- turn reading — so the heading carries no badge. Only a fork badges the
-- frontmatter fold's sign column. Pure state, no provider traffic.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local fold = require("harness.ui.fold")
local badge = require("harness.ui.badge")
local structure = require("harness.model.structure")

local function heading(scan, role)
  for _, h in ipairs(scan.headings) do
    if h.role == role then
      return h.line
    end
  end
  return nil
end

-- A reply that cost more than the guard allowed and then was stopped.
local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "---",
  "description: no fork",
  "---",
  "",
  "# @system",
  "",
  "helpful",
  "",
  "# @user",
  "",
  "go",
  "",
  '<!-- yap:event {"type":"cost_override","combo":"mock/m1","estimate_usd":1.25,"ts":"2025-09-29T19:22:33Z"} -->',
  "",
  "# @assistant",
  "",
  "reply",
  "",
  '<!-- yap:event {"type":"turn_stopped","outcome":"stopped","ts":"2025-09-29T19:22:33Z"} -->',
  "",
})

local p = structure.parse(buf)
local assistant = assert(heading(p, "assistant"), "no assistant heading")
local finish = vim.api.nvim_buf_line_count(buf)

assert(#p.events == 2, "events: " .. #p.events)
local cost, stop = p.events[1], p.events[2]
assert(cost.kind == "cost_override" and cost.assistant == assistant, "cost: " .. vim.inspect(cost))
assert(
  stop.kind == "turn_stopped" and stop.outcome == "stopped" and stop.assistant == assistant,
  "stop: " .. vim.inspect(stop)
)

-- A cost override or stop marker is historical content, not a summary on the
-- `# @assistant` line: only a turn reading badges the heading.
local sgn = badge.sign(buf, assistant, finish)
assert(sgn == nil, "assistant heading must not badge: " .. vim.inspect(sgn))

-- No fork marker here: the frontmatter fold stays a plain string.
assert(fold.text(1, 3) == "▸ options", "frontmatter badge without fork: " .. vim.inspect(fold.text(1, 3)))

-- A fork is a session-level fact and badges the frontmatter fold's sign
-- column.
local fork_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(fork_buf)
vim.api.nvim_buf_set_lines(fork_buf, 0, -1, false, {
  "---",
  "description: fork",
  "---",
  "",
  "# @system",
  "",
  "helpful",
  "",
  "# @user",
  "",
  "go",
  "",
  '<!-- yap:event {"type":"session_forked","source":"file:///src","ts":"2025-09-29T19:22:33Z"} -->',
  "",
})
local fork_sign = badge.sign(fork_buf, 1, 3)
assert(fork_sign and fork_sign.text == "󰓁" and fork_sign.hl == "YapBadgeComment", vim.inspect(fork_sign))

-- A reopened session's resume marker also leaves the heading unbadged.
local resume_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(resume_buf)
vim.api.nvim_buf_set_lines(resume_buf, 0, -1, false, {
  "# @user",
  "",
  "continue",
  "",
  '<!-- yap:event {"type":"session_resumed","text":"Session resumed","ts":"2025-09-29T19:22:33Z"} -->',
  "",
  "# @assistant",
  "",
  "answer",
  "",
})
local resume_sign =
  badge.sign(resume_buf, heading(structure.parse(resume_buf), "assistant"), vim.api.nvim_buf_line_count(resume_buf))
assert(resume_sign == nil, "resumed assistant heading must not badge: " .. vim.inspect(resume_sign))

print("OK event badges")
