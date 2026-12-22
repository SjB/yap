local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")
vim.o.laststatus = 2
local chat = yap.new({ provider = "mock", model = "m1" })
local raw = "printf 'first\\nsecond'\n  echo second && echo third\ncat <<'EOF'\nfull payload\nEOF\necho last"
local reason = "custom policy: review this destination before running"
state.pending_approvals[chat] = {
  id = "multiline",
  tool = "bash",
  command = vim.json.encode({ command = raw }),
  reason = reason,
}
guard.toggle(chat)
local board = assert(guard.buf(chat))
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
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local pending, summary = row("$ printf")
assert(summary:find(" · " .. reason, 1, true), "unknown reason must remain intact beside first command line")
local previous = pending
for _, command in ipairs({ "echo second", "&& echo third", "cat <<'EOF'", "full payload", "EOF", "echo last" }) do
  local found
  for i = previous + 1, #lines() do
    if lines()[i]:find(command, 1, true) then
      found = i
      break
    end
  end
  assert(found, "pending multiline command lost or reordered: " .. command)
  previous = found
end
assert(previous == #lines(), "full reason must be collapsed initially")
local collapsed = lines()
vim.api.nvim_win_set_cursor(win, { pending, 3 })
key("Y")
assert(vim.fn.getreg('"') == raw and vim.fn.getreg("+") == raw, "pending copy changed raw multiline command")
key("<Tab>")
local expanded = lines()
assert(#expanded == #collapsed + 1, "expansion must add only the full reason")
assert(vim.deep_equal(vim.list_slice(expanded, 1, #collapsed), collapsed), "expansion changed command lines")
assert(vim.trim(expanded[#expanded]):sub(-#reason) == reason, "expansion lost exact unknown policy reason")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), { pending, 3 }), "expansion moved selection")
guard.touch(chat)
assert(vim.deep_equal(lines(), expanded), "refresh forgot expanded state")
-- Continuation and reason lines belong to the same approval, including copy/toggle actions.
vim.api.nvim_win_set_cursor(win, { #expanded, 0 })
key("Y")
assert(vim.fn.getreg('"') == raw and vim.fn.getreg("+") == raw, "copy from full reason changed raw command")
key("za")
assert(vim.deep_equal(lines(), collapsed), "collapse lost multiline command lines or compact reason")
assert(vim.api.nvim_win_get_cursor(win)[1] == pending, "collapse from detail lost approval selection")
guard.toggle(chat)
guard.toggle(chat)
assert(vim.deep_equal(lines(), collapsed), "reopen forgot collapsed pending reason")
print("OK pending Guard multiline and compact reasons")
