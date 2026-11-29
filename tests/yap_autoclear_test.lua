local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local autoclear = require("harness.client.autoclear")
local state = require("harness.state")

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.fn.mkdir(tmp .. "/templates", "p")
vim.fn.mkdir(tmp .. "/skills", "p")

yap.setup({
  bin = th.BIN,
  templates_dir = tmp .. "/templates",
  skills_dir = tmp .. "/skills",
})

-- The fixture starts with three tool results; add more to test retention.
local function session_with_tools(extra)
  local buf = yap.new()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    "# @system",
    "",
    "sys",
    "",
    "# @user",
    "",
    "do it",
    "",
    "# @assistant",
    "",
    '<!-- yap:tool {"id":"b1","name":"bash","arguments":{"command":"ls"}} -->',
    "file1",
    "file2",
    "file3",
    "<!-- /yap:tool -->",
    "",
    "Some text.",
    "",
    "<!-- yap:tool",
    "{",
    '  "id": "w1",',
    '  "name": "write",',
    '  "arguments": { "path": "/tmp/x", "content": "big" }',
    "}",
    "-->",
    "Successfully wrote 3 bytes to /tmp/x",
    "<!-- yap:ui -->",
    "+big",
    "<!-- /yap:ui -->",
    "<!-- /yap:tool -->",
    "",
    "Done.",
    "",
    '<!-- yap:tool {"id":"b2","name":"bash","arguments":{"command":"pwd"}} -->',
    "/tmp",
    "<!-- /yap:tool -->",
    "",
    "All done.",
    "",
    "# @user",
    "",
  })
  for i = 1, extra or 0 do
    local insert_at = vim.api.nvim_buf_line_count(buf) - 2
    vim.api.nvim_buf_set_lines(buf, insert_at, insert_at, false, {
      ('<!-- yap:tool {"id":"extra%d","name":"read","arguments":{}} -->'):format(i),
      ("extra result %d"):format(i),
      "<!-- /yap:tool -->",
      "",
    })
  end
  return buf
end

-- The default cap triggers on large windows, preserving eight results.
do
  local buf = session_with_tools(6)
  state.last_turn[buf] = { context_prompt = 64000, context_window = 1000000 }
  local before = th.lines(buf)
  autoclear.after_turn(buf)
  vim.wait(50)
  assert(th.lines(buf) == before, "auto-clear ran at the budget")
  state.last_turn[buf].context_prompt = 64001
  local sent = false
  local original_send = yap.send
  yap.send = function()
    sent = true
  end
  autoclear.after_turn(buf)
  th.wait_until(function()
    local text = th.lines(buf)
    return text:find("[output cleared", 1, true) ~= nil
  end, "auto-clear did not clear", 2000, 10)
  yap.send = original_send
  assert(not sent, "auto-clear sent a turn")
  local text = th.lines(buf)
  assert(select(2, text:gsub("%[output cleared", "")) == 1, "expected exactly one cleared result")
  assert(not text:match("file1"), "oldest body not cleared")
  assert(text:match("Successfully wrote"), "second-oldest body was not kept")
  assert(text:match("\n/tmp\n"), "third-oldest body was not kept")
  for i = 1, 6 do
    assert(text:find(("extra result %d\n"):format(i), 1, true), "recent result was not kept")
  end
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- Small windows use the lower ratio threshold.
do
  yap.config.auto_clear = { enabled = true, budget_ratio = 0.75, budget_tokens = 64000, keep = 1 }
  local buf = session_with_tools()
  state.last_turn[buf] = { context_prompt = 749, context_window = 1000 }
  autoclear.after_turn(buf)
  vim.wait(50)
  assert(not th.lines(buf):match("%[output cleared"), "under-budget after_turn cleared")
  state.last_turn[buf].context_prompt = 751
  autoclear.after_turn(buf)
  th.wait_until(function()
    return th.lines(buf):match("%[output cleared") ~= nil
  end, "small-window threshold did not clear", 2000, 10)
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── no catalog window falls back to the absolute token budget ─────────────
do
  yap.config.auto_clear = { enabled = true, budget_tokens = 100, keep = 1 }
  local buf = session_with_tools()
  state.last_turn[buf] = { context_prompt = 500 } -- no context_window
  autoclear.after_turn(buf)
  th.wait_until(function()
    return th.lines(buf):match("%[output cleared") ~= nil
  end, "fallback budget did not clear", 2000, 10)
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── enabled = false is a no-op ─────────────────────────────────────────────
do
  yap.config.auto_clear = { enabled = false, budget_tokens = 1, keep = 1 }
  local buf = session_with_tools()
  state.last_turn[buf] = { context_prompt = 900, context_window = 1000 }
  autoclear.after_turn(buf)
  vim.wait(50)
  assert(not th.lines(buf):match("%[output cleared"), "disabled after_turn cleared")
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- ── no context reading is not treated as over budget ───────────────────────
do
  yap.config.auto_clear = { enabled = true, budget_tokens = 1, keep = 1 }
  local buf = session_with_tools()
  state.last_turn[buf] = nil
  autoclear.after_turn(buf)
  vim.wait(50)
  assert(not th.lines(buf):match("%[output cleared"), "missing context reading cleared")
  vim.api.nvim_buf_delete(buf, { force = true })
end

print("OK autoclear")
