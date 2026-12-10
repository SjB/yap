local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local parent = yap.new()
local audit = require("harness.client.audit")

-- Two children sharing a parent must keep their mirrored-tail partial lines
-- independent: interleaved writes must not merge into one line.
local tail = audit.ensure(parent)
audit.append_tail(parent, "a", "from A: ")
audit.append_tail(parent, "b", "from B: ")
audit.append_tail(parent, "b", "second\n")
audit.append_tail(parent, "a", "first\n")
audit.flush_tail(parent, "a")
audit.flush_tail(parent, "b")
local text = table.concat(vim.api.nvim_buf_get_lines(tail.bufnr, 0, -1, false), "\n")
assert(text:find("from B: second", 1, true), "B line mangled: " .. text)
assert(text:find("from A: first", 1, true), "A line mangled: " .. text)
assert(not text:find("from A: from B:", 1, true), "partial lines interleaved: " .. text)
print("OK subagent parallel")
