local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local document = require("harness.model.document")
yap.setup({ bin = th.BIN })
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
  "<!-- yap:events [",
  '  {"type":"guard_decision","outcome":"approved"},',
  '  {"type":"tool_duration","ms":42000}',
  "] -->",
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
local notices = {}
local notify = vim.notify
vim.notify = function(msg)
  notices[#notices + 1] = msg
end
yap.clear(buf, 1)
vim.notify = notify
assert(#notices == 0, "successful clear should not notify: " .. table.concat(notices, " | "))
local text = th.lines(buf)
-- the two older regions are cleared, the last one is kept
assert(not text:match("file1"), "old bash body not cleared")
assert(not text:match("Successfully wrote"), "old write body not cleared")
assert(select(2, text:gsub("%[output cleared", "")) == 2, "expected 2 placeholders: " .. text)
-- headers (flattened call transcript) and ui diffs survive
assert(text:match('"command":"ls"'), "header was cleared")
assert(text:match("%+big"), "ui diff was cleared")
assert(text:match("\n/tmp\n"), "last region should be kept: " .. text)
assert(text:find('<!-- yap:events [\n  {"type":"guard_decision","outcome":"approved"},\n  {"type":"tool_duration","ms":42000}\n] -->', 1, true), "bundle was cleared: " .. text)
assert(#th.events(text) >= 2, "bundle helper lost cleared tool events")
-- placeholders carry an exact audit-log path (file.jsonl:line[-line]); the
-- audit log is absent here, so they fall back to the path with a '?' line
assert(text:match("%.jsonl:%?%]"), "placeholder missing audit path: " .. text)
-- the context still parses: three tool regions flattened into one assistant
-- transcript; the two cleared bodies are the placeholder, the last is /tmp
local asst
for _, m in ipairs(document.messages(buf)) do
  if m.role == "assistant" then
    asst = m
  end
end
assert(asst, "no assistant message after clear")
assert(select(2, asst.content:gsub("%[output cleared", "")) == 2, "expected 2 placeholders: " .. asst.content)
assert(asst.content:match("\n/tmp\n") or asst.content:match("^/tmp\n"), "last region result kept: " .. asst.content)
assert(not asst.content:find('"tool_duration"', 1, true), "bundle JSON entered history: " .. asst.content)
assert(not asst.content:find("] -->", 1, true), "bundle closer entered history: " .. asst.content)
-- idempotent
vim.notify = function(msg)
  notices[#notices + 1] = msg
end
yap.clear(buf, 1)
vim.notify = notify
assert(#notices == 0, "idempotent clear should not notify: " .. table.concat(notices, " | "))
assert(th.lines(buf) == text, "second clear changed the buffer")
print("OK clear")
