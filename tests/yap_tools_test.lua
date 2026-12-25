local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local frontmatter = require("harness.model.frontmatter")
yap.setup({ bin = th.ROOT .. "/tests/mock_tools.py" })

-- 1. a normal session is unrestricted: no `tools:` frontmatter block, so the
-- built-in tools and any runtime-discovered MCP tools are all available.
local buf = yap.new()
local fm = frontmatter.parse(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
assert(fm.tools == nil, "normal session should be unrestricted: " .. vim.inspect(fm and fm.tools))

-- 2. an explicit allowlist (as a subagent passes) is written and sent as-is.
local buf2 = yap.new({ tools = { "ls", "read" } })
local fm2 = frontmatter.parse(vim.api.nvim_buf_get_lines(buf2, 0, -1, false))
assert(
  fm2.tools and vim.deep_equal(fm2.tools, { "ls", "read" }),
  "explicit allowlist not written: " .. vim.inspect(fm2 and fm2.tools)
)
vim.api.nvim_buf_set_lines(buf2, -1, -1, false, { "hi" })
yap.send()
th.wait_until(function()
  local text = th.lines(buf2)
  return text:find("received-tools:ls,read codemode:off", 1, true) ~= nil
end, "explicit allowlist did not reach the binary", 2000, 20)

yap.setup({ bin = th.ROOT .. "/tests/mock_tools.py", codemode = true })
local buf3 = yap.new({ tools = { "read", "codemode" } })
vim.api.nvim_buf_set_lines(buf3, -1, -1, false, { "batch two reads" })
yap.send()
th.wait_until(function()
  return th.lines(buf3):find("received-tools:codemode,read codemode:on", 1, true) ~= nil
end, "Code Mode opt-in did not reach the binary", 2000, 20)

print("OK tool allowlist and Code Mode flag")
