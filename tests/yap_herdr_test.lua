-- yap-test: mock_approval_safe
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK, notify_done = false, herdr = false })
local state = require("harness.state")
local fake = vim.fn.tempname()
local log = vim.fn.tempname()
vim.fn.writefile({
  "#!/bin/sh",
  [[printf '%s\t%s\n' "$HERDR_SOCKET_PATH" "$*" >> ]] .. vim.fn.shellescape(log),
}, fake)
assert(vim.uv.fs_chmod(fake, 448)) -- 0700
vim.env.HERDR_ENV = "1"
vim.env.HERDR_BIN_PATH = fake
vim.env.HERDR_PANE_ID = "w9:p2"
vim.env.HERDR_SOCKET_PATH = "/fake/herdr.sock"

local function reports()
  return vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
end

local seq = 0
local function expect(n, status)
  th.wait_until(function()
    return #reports() >= n
  end, "missing Herdr report: " .. status)
  local line = reports()[n]
  local action, number, suffix = line:match("^/fake/herdr%.sock\tpane (%S+) w9:p2 %-%-source yap %-%-agent yap %-%-seq (%d+)(.*)$")
  assert(number and tonumber(number) > seq, line)
  seq = tonumber(number)
  if status == "release" then
    assert(action == "release-agent" and suffix == "", line)
  else
    assert(action == "report-agent" and suffix == " --state " .. status, line)
  end
end

local a = yap.new()
vim.wait(50, function()
  return #reports() > 0
end)
assert(#reports() == 0, "herdr=false still reported")
yap.config.herdr = true
local b = yap.new()
expect(1, "idle")

local function send(buf)
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "request approval" })
  assert(yap.send(buf))
  th.wait_until(function()
    return state.pending_approvals[buf]
  end, "approval did not park")
end

-- A hidden session still owns the pane's status. A second turn starting or
-- the first one finishing must not override the other parked approval.
send(a)
expect(2, "working")
expect(3, "blocked")
send(b)
yap.answer_approval(a, false)
th.wait_until(function()
  return not yap.is_running(a)
end, "first turn did not finish")
assert(#reports() == 3, "a different turn overwrote blocked")
yap.answer_approval(b, false)
expect(4, "working")
expect(5, "idle")

-- A cancelled turn must clear blocked even though it does not emit YapTurnDone.
local c = yap.new()
send(c)
expect(6, "working")
expect(7, "blocked")
yap.stop(c)
yap.stop(c) -- hard stop: a soft stop lets the parked tool finish first
expect(8, "idle")
assert(not yap.is_running(c), "cancelled turn still active")

vim.api.nvim_exec_autocmds("VimLeavePre", { modeline = false })
expect(9, "release")
print("OK Herdr status")
