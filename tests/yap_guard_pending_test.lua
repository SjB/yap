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
assert(summary:find("…", 1, true), "long inline activity must be clipped")
assert(#lines() == 1, "collapsed pending approval must stay on the session row")
local collapsed = lines()
vim.api.nvim_win_set_cursor(win, { pending, 0 })
key("Y")
assert(vim.fn.getreg('"') == raw and vim.fn.getreg("+") == raw, "pending copy changed raw multiline command")
key("<Tab>")
local expanded = lines()
local raw_lines = vim.split(raw, "\n", { plain = true })
assert(#expanded == #collapsed + #raw_lines + 1, "expansion must reveal raw command lines and full reason")
assert(expanded[pending] == summary, "expansion changed inline summary")
for i, command in ipairs(raw_lines) do
  assert(expanded[pending + i]:sub(-#command) == command, "pending multiline command lost or reordered: " .. command)
end
assert(vim.trim(expanded[#expanded]):sub(-#reason) == reason, "expansion lost exact unknown policy reason")
assert(vim.deep_equal(vim.api.nvim_win_get_cursor(win), { pending, 0 }), "expansion moved selection")
guard.touch(chat)
assert(vim.deep_equal(lines(), expanded), "refresh forgot expanded state")
-- Continuation and reason lines belong to the same approval, including copy/toggle actions.
vim.api.nvim_win_set_cursor(win, { #expanded, 0 })
key("Y")
assert(vim.fn.getreg('"') == raw and vim.fn.getreg("+") == raw, "copy from full reason changed raw command")
key("za")
assert(vim.deep_equal(lines(), collapsed), "collapse did not restore compact activity")
assert(vim.api.nvim_win_get_cursor(win)[1] == pending, "collapse from detail lost approval selection")
guard.toggle(chat)
guard.toggle(chat)
assert(vim.deep_equal(lines(), collapsed), "reopen forgot collapsed pending reason")
print("OK pending Guard multiline and compact reasons")
