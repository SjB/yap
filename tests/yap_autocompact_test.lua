local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local autocompact = require("harness.client.autocompact")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.fn.mkdir(tmp .. "/templates", "p")
vim.fn.mkdir(tmp .. "/skills", "p")

yap.setup({
  bin = th.BIN,
  templates_dir = tmp .. "/templates",
  skills_dir = tmp .. "/skills",
})

-- A buffer with a system block and a couple of turns, ending on the trailing
-- user prompt.
local function session_with_turns()
  local buf = yap.new({ provider = "mock", model = "m1" })
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ui
  for i, l in ipairs(lines) do
    if l:match("^# @user%s*$") then
      ui = i
      break
    end
  end
  vim.api.nvim_buf_set_lines(buf, ui - 1, -1, false, {
    "# @user",
    "",
    "first question",
    "",
    "# @assistant",
    "",
    "first answer",
    "",
    "# @user",
    "",
    "second question",
    "",
  })
  return buf
end

-- ── tail_tokens counts the conversation below the system block ────────────
do
  local buf = session_with_turns()
  assert(autocompact.tail_tokens(buf) > 0, "tail_tokens should be positive")
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── after_turn over budget runs the :YapCompact recipe (prompt + send) ────
do
  yap.config.auto_compact = { enabled = true, budget_tokens = 1 }
  local buf = session_with_turns()
  local sent = false
  local original_send = yap.send
  yap.send = function() sent = true end
  autocompact.after_turn(buf)
  th.wait_until(function() return sent end, "after_turn did not send", 2000, 10)
  yap.send = original_send
  local text = th.lines(buf)
  assert(
    text:match("Summarize the conversation above into a compact markdown summary"),
    "compact prompt missing: " .. text
  )
  assert(vim.b[buf].yap_compact_pending == true, "yap_compact_pending not set")
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── after_turn under budget leaves the buffer alone ────────────────────────
do
  yap.config.auto_compact = { enabled = true, budget_tokens = 1000000 }
  local buf = session_with_turns()
  local sent = false
  local original_send = yap.send
  yap.send = function() sent = true end
  autocompact.after_turn(buf)
  vim.wait(50)
  yap.send = original_send
  assert(not sent, "under-budget after_turn sent")
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── enabled = false is a no-op ─────────────────────────────────────────────
do
  yap.config.auto_compact = { enabled = false, budget_tokens = 1 }
  local buf = session_with_turns()
  local sent = false
  local original_send = yap.send
  yap.send = function() sent = true end
  autocompact.after_turn(buf)
  vim.wait(50)
  yap.send = original_send
  assert(not sent, "disabled after_turn sent")
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── a compaction summary turn does not re-trigger ──────────────────────────
do
  yap.config.auto_compact = { enabled = true, budget_tokens = 1 }
  local buf = session_with_turns()
  local sent = false
  local original_send = yap.send
  yap.send = function() sent = true end
  autocompact.after_turn(buf, true)
  vim.wait(50)
  yap.send = original_send
  assert(not sent, "was_compact after_turn re-triggered")
  vim.api.nvim_buf_delete(buf, { force = true })
end

print("OK autocompact")
