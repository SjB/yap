local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local root = vim.fn.tempname()
local yap = th.boot({ plugin = true, sessions_dir = root, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")
local work = require("harness.ui.work")
local fm = require("harness.model.frontmatter")
vim.o.columns, vim.o.lines, vim.o.laststatus = 130, 60, 2
local function session(label, parent)
  local buf = yap.new({ provider = "mock", model = "m1", hidden = true })
  fm.update(buf, { description = label })
  if parent then
    vim.b[buf].yap_agent = label
    vim.b[buf].yap_subagent_parent = parent
    work.remember(buf, parent)
  end
  return buf
end
local parent = session("inline-parent")
local child = session("inline-child", parent)
local other = session("inline-other")
local raw = "  printf 'first\\nsecond'\necho second && echo third\ncat <<'EOF'\nfull payload\nEOF\necho last"
local reason = "custom policy: review this destination\nexact second reason"
local call = { id = "repeated", occurrence = 2 }
state.last_tool_call[child] = call
state.pending_approvals[child] = {
  id = "child-approval",
  tool = "bash",
  command = vim.json.encode({ command = raw }),
  reason = reason,
}
state.pending_approvals[other] = {
  id = "other-approval",
  tool = "bash",
  command = '{"command":"echo other"}',
  reason = "other policy",
}
local parent_path = vim.b[parent].yap_path
local saved_path = vim.fn.fnamemodify(parent_path, ":h") .. "-old/session.md"
vim.fn.mkdir(vim.fn.fnamemodify(saved_path, ":h"), "p")
vim.fn.writefile({
  "---",
  "provider: mock",
  "model: m1",
  "agent: inline-saved",
  "subagent_parent: " .. vim.fn.fnamemodify(parent_path, ":h"),
  "---",
  "",
  "# @user",
  "task",
}, saved_path)
work.discover(parent)
guard.record_result(parent, { tool = "bash", command = '{"command":"echo settled"}' }, true)
guard.toggle(parent)
local board = assert(guard.buf(parent))
local win = vim.api.nvim_get_current_win()
local function lines()
  return vim.api.nvim_buf_get_lines(board, 0, -1, false)
end
local function row(text)
  for i, line in ipairs(lines()) do
    if line:find(text, 1, true) then
      return i, line
    end
  end
end
local function select(text, col)
  vim.api.nvim_set_current_win(win)
  vim.api.nvim_win_set_cursor(win, { assert(row(text), "missing " .. text .. "\n" .. th.lines(board)), col or 0 })
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local reveals, answers, scratches, autos, live = {}, {}, {}, {}, {}
yap.reveal_call = function(...)
  reveals[#reveals + 1] = { ... }
end
yap.answer_approval = function(...)
  answers[#answers + 1] = { ... }
end
yap.scratch_toggle = function(...)
  scratches[#scratches + 1] = { ... }
end
yap.live = function(...)
  live[#live + 1] = { ... }
end
local auto = guard.toggle_auto_accept
guard.toggle_auto_accept = function(owner)
  autos[#autos + 1] = owner
end
local notices = {}
vim.notify = function(text)
  notices[#notices + 1] = text
end

local child_line, summary = row("inline-child")
assert(summary:find("$ printf", 1, true), "pending summary is not inline")
assert(summary:find("…", 1, true), "compact summary must show truncation")
assert(not summary:find("bash approval", 1, true), "placeholder activity remains")
assert(not row("exact second reason"), "pending details must default collapsed")
for _, line in ipairs(lines()) do
  assert(not line:match("^%s*full payload%s*$"), "pending command detail leaked below session")
end
select("inline-child", 3)
local footer = guard.statusline()
assert(footer:find("approve", 1, true) and footer:find("deny", 1, true), "pending footer lacks r/d")
assert(not footer:find("output", 1, true), "pending footer offers output")
key("t")
assert(#live == 0 and notices[#notices]:find("has not run", 1, true), "pending t must explain, not open output")
key("r")
key("d")
assert(
  answers[1][1] == child and answers[1][2] == true and answers[2][1] == child and answers[2][2] == false,
  "inline approval answered wrong session"
)
key("<CR>")
assert(reveals[#reveals][1] == vim.b[child].yap_path and reveals[#reveals][2] == call, "Enter lost exact call")
key("s")
key("a")
key("<C-w>v")
assert(scratches[1][1] == child and autos[1] == parent, "session actions lost actual child/owner")
assert(
  reveals[#reveals][1] == vim.b[child].yap_path and reveals[#reveals][2] == nil and reveals[#reveals][3] == "vsplit",
  "split must open actual session, not unwrap approval"
)
key("Y")
assert(vim.fn.getreg('"') == raw and vim.fn.getreg("+") == raw, "inline copy lost raw command")
local collapsed = lines()
key("<Tab>")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), { child_line, 3 }), "expand moved session cursor")
for _, line in ipairs(vim.split(raw, "\n", { plain = true })) do
  assert(row(line), "expanded pending command lost raw line: " .. line)
end
assert(row("exact second reason"), "expanded reason lost multiline detail")
select("exact second reason")
key("Y")
assert(vim.fn.getreg('"') == raw and vim.fn.getreg("+") == raw, "detail copy is not actionable")
key("r")
assert(answers[#answers][1] == child, "detail approval scope changed")
key("<CR>")
assert(reveals[#reveals][2] == call, "detail inspect lost call")
key("<Tab>")
assert(vim.deep_equal(lines(), collapsed), "detail collapse did not restore compact board")
assert(vim.api.nvim_win_get_cursor(win)[1] == row("inline-child"), "detail collapse lost session selection")
-- Selection is a session key, so resolving its approval must not move to its parent.
select("inline-child", 3)
state.pending_approvals[child] = nil
guard.touch()
assert(
  vim.deep_equal(vim.api.nvim_win_get_cursor(win), { assert(row("inline-child")), 3 }),
  "resolution lost session key"
)
key("r")
local count = #answers
key("d")
assert(#answers == count, "ordinary session answered another approval")
key("<CR>")
assert(
  reveals[#reveals][1] == vim.b[child].yap_path and reveals[#reveals][2] == nil,
  "session Enter stopped inspecting"
)
state.pending_approvals[child] = { id = "again", tool = "bash", command = '{"command":"echo again"}' }
guard.touch()
select("inline-parent")
key("]a")
assert(vim.api.nvim_win_get_cursor(win)[1] == row("inline-child"), "]a did not visit requesting child")
key("]a")
assert(vim.api.nvim_win_get_cursor(win)[1] == row("inline-other"), "]a did not visit next pending root")
key("]a")
assert(vim.api.nvim_win_get_cursor(win)[1] == row("inline-child"), "]a did not wrap")
key("[a")
assert(vim.api.nvim_win_get_cursor(win)[1] == row("inline-other"), "[a did not wrap backwards")

select("Earlier subagents")
local inspected = #reveals
key("<CR>")
assert(row("inline-saved") and #reveals == inspected, "Earlier Enter must toggle, not inspect")
key("<CR>")
assert(not row("inline-saved"), "Earlier Enter did not collapse")
select("Recent approvals")
assert(row("Recent approvals · 1") and not row("echo settled"), "Recent approvals must default collapsed with count")
key("<CR>")
assert(row("echo settled"), "Recent Enter did not expand")
key("<CR>")
assert(not row("echo settled"), "Recent Enter did not collapse")
assert(vim.api.nvim_win_get_cursor(win)[1] == row("Recent approvals"), "Recent collapse moved cursor")
key("<Tab>")
assert(row("echo settled"), "Recent Tab did not expand")
guard.touch()
assert(row("echo settled") and not vim.wo[win].foldenable, "Recent uses native folds or forgot expansion")
select("echo settled")
key("<CR>")
assert(reveals[#reveals][1] == parent_path, "settled entry Enter stopped inspecting")
-- Buffer footer and statusline share the same pending action scope.
vim.o.laststatus = 3
select("inline-child")
guard.touch()
assert(
  lines()[#lines()]:find("r approve", 1, true) and lines()[#lines()]:find("d deny", 1, true),
  "buffer footer lacks pending actions"
)
guard.toggle_auto_accept = auto
vim.fn.delete(root, "rf")
print("OK inline Guard approvals, session action scope, detail, groups, footer and navigation")
