local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local document = require("harness.model.document")
local buf = yap.new()
local lines = {
  "# @user",
  "",
  "Weather in Amsterdam?",
  "",
  "# @assistant",
  "",
  "Let me check.",
  "",
}
local tool_start = #lines
vim.list_extend(lines, {
  '<!-- yap:tool {"id":"call_1","name":"get_weather","arguments":{"city":"Amsterdam"}} -->',
  "Weather in Amsterdam: 18 degrees, sunny",
  "<!-- yap:ui -->",
  "```",
  "Amsterdam: 18C",
  "```",
  "<!-- /yap:ui -->",
  "<!-- /yap:tool -->",
})
local tool_end = #lines
vim.list_extend(lines, { "", "It is 18 degrees and sunny in Amsterdam.", "", "# @user", "" })
vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

local msgs = document.messages(buf)
assert(
  vim.deep_equal(msgs, {
    { role = "user", content = "Weather in Amsterdam?" },
    {
      role = "assistant",
      content = table.concat({
        "Let me check.",
        "",
        "Tool call: get_weather",
        'Arguments: {"city":"Amsterdam"}',
        "Tool result:",
        "Weather in Amsterdam: 18 degrees, sunny",
        "",
        "It is 18 degrees and sunny in Amsterdam.",
      }, "\n"),
    },
  }),
  "unexpected messages before tool deletion: " .. vim.inspect(msgs)
)

-- Delete only the tool span and query Go again with the same buffer.
vim.api.nvim_buf_set_lines(buf, tool_start, tool_end, true, {})
local edited = document.messages(buf)
assert(
  vim.deep_equal(edited, {
    { role = "user", content = "Weather in Amsterdam?" },
    { role = "assistant", content = "Let me check.\n\n\nIt is 18 degrees and sunny in Amsterdam." },
  }),
  "unexpected messages after tool deletion: " .. vim.inspect(edited)
)
print("OK")
