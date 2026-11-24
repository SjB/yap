local ROOT = vim.env.YAP_ROOT or vim.fn.getcwd()
vim.opt.rtp:prepend(ROOT)
local yap = require("harness")
local document = require("harness.model.document")
local structure = require("harness.model.structure")
local autocompact = require("harness.client.autocompact")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.fn.mkdir(tmp .. "/templates", "p")
vim.fn.mkdir(tmp .. "/skills", "p")

yap.setup({
  bin = ROOT .. "/yap",
  templates_dir = tmp .. "/templates",
  skills_dir = tmp .. "/skills",
})

-- A buffer with a system block and two turns, ending on the trailing user
-- prompt. Reuses yap.new's frontmatter + system message.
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

-- ── insert_anchor marks the cut; the Go server flattens through it ──────
do
  local buf = session_with_turns()
  assert(autocompact.insert_anchor(buf, { "Everything above is summarized." }))
  local compact
  for _, r in ipairs(structure.parse(buf).regions) do
    if r.kind == "compact" then
      compact = r
    end
  end
  assert(compact, "no compact region after insert_anchor")
  -- The flattened request keeps the system message, drops the history, and
  -- emits the summary as an assistant message before the trailing user turn.
  local msgs = document.messages(buf)
  local roles = {}
  for _, m in ipairs(msgs) do
    roles[#roles + 1] = m.role
  end
  assert(vim.deep_equal(roles, { "system", "assistant", "user" }), "roles: " .. vim.inspect(roles))
  assert(msgs[2].content == "Everything above is summarized.", "summary content: " .. msgs[2].content)
  assert(msgs[3].content == "second question", "tail content: " .. msgs[3].content)
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── tail_tokens counts only the conversation below the last anchor ────────
do
  local buf = session_with_turns()
  local before = autocompact.tail_tokens(buf)
  assert(before > 0, "tail_tokens should be positive: " .. before)
  autocompact.insert_anchor(buf, { "summary" })
  local after = autocompact.tail_tokens(buf)
  assert(after < before, ("tail should shrink after anchoring: %d !< %d"):format(after, before))
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── after_turn in truncate mode inserts an empty anchor over budget ───────
do
  yap.config.auto_compact = { mode = "truncate", budget_tokens = 1 }
  local buf = session_with_turns()
  autocompact.after_turn(buf)
  local compact
  for _, r in ipairs(structure.parse(buf).regions) do
    if r.kind == "compact" then
      compact = r
    end
  end
  assert(compact, "truncate after_turn did not insert an anchor")
  -- Empty body: the request drops the history with no summary message.
  local roles = {}
  for _, m in ipairs(document.messages(buf)) do
    roles[#roles + 1] = m.role
  end
  assert(vim.deep_equal(roles, { "system", "user" }), "roles: " .. vim.inspect(roles))
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── after_turn under budget leaves the buffer alone ────────────────────────
do
  yap.config.auto_compact = { mode = "truncate", budget_tokens = 1000000 }
  local buf = session_with_turns()
  local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  autocompact.after_turn(buf)
  local after = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert(vim.deep_equal(before, after), "under-budget after_turn modified the buffer")
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── mode = "off" is a no-op ────────────────────────────────────────────────
do
  yap.config.auto_compact = { mode = "off", budget_tokens = 1 }
  local buf = session_with_turns()
  local before = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  autocompact.after_turn(buf)
  local after = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  assert(vim.deep_equal(before, after), "off-mode after_turn modified the buffer")
  vim.api.nvim_buf_delete(buf, { force = true })
end

print("OK autocompact")
