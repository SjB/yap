local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({
  plugin = true,
  acp_agents = { mock = { "python3", th.ROOT .. "/tests/mock_acp_agent.py" } },
})
local document = require("harness.model.document")
local structure = require("harness.model.structure")
local state = require("harness.state")
local function open()
  vim.cmd("Yap acp:mock")
  local buf = vim.api.nvim_get_current_buf()
  assert(vim.b[buf].yap_provider == "acp")
  assert(vim.b[buf].yap_model == "mock")
  assert(#structure.parse(buf).headings == 1, "ACP starts with a single user prompt")
  return buf
end
local function send(buf, prompt)
  document.append_message(buf, "user", { prompt })
  assert(yap.send(buf), "ACP prompt did not start")
end
local function settle(buf)
  th.wait_until(function()
    return not yap.is_running(buf)
  end, "ACP turn did not finish")
end

local buf = open()
state.auto_accept[buf] = true
assert(not yap.send(buf), "empty prompt should be rejected before starting the agent")
send(buf, "first")
th.wait_until(function()
  return state.pending_approvals[buf] ~= nil
end, "ACP permission did not reach guard")
local permission = state.pending_approvals[buf]
assert(permission.command:find("example.txt", 1, true), "guard did not show tool input")
yap.answer_approval(buf, true, true)
assert(state.pending_approvals[buf] == permission, "ACP approval allowed an automatic answer")
yap.answer_approval(buf, true)
settle(buf)
assert(state.awaiting[buf], th.lines(buf))
assert(th.lines(buf):find("Tool output", 1, true), th.lines(buf))
assert(#structure.tool_regions(buf) == 1, "ACP tool did not produce a foldable region")
assert(#structure.parse(buf).headings == 3, "agent output altered transcript headings")

send(buf, "second")
settle(buf)
assert(state.awaiting[buf], th.lines(buf))
assert(th.lines(buf):find("Reply to second", 1, true), th.lines(buf))

local parsed = structure.parse(buf)
local row = parsed.headings[2].line
vim.api.nvim_buf_set_lines(buf, row, row + 1, false, { "Edited reply" })
document.append_message(buf, "user", { "third" })
assert(not yap.send(buf), "edited ACP history was sent")
assert(not yap.is_running(buf), "rejected send should leave the buffer idle")

local stop = open()
send(stop, "stop")
th.wait_until(function()
  return state.pending_approvals[stop] ~= nil
end, "ACP permission did not reach guard before cancellation")
yap.stop(stop)
settle(stop)
assert(state.stopped[stop], th.lines(stop))
assert(not state.pending_approvals[stop], "stale approval after cancellation")
assert(th.lines(stop):find("Reply to stop", 1, true), "cancel lost the partial reply")
document.append_message(stop, "user", { "second" })
assert(not yap.send(stop), "cancelled ACP session should require a fresh agent session")

local edited = open()
send(edited, "edit while running")
th.wait_until(function()
  return state.pending_approvals[edited] ~= nil
end, "ACP edit test never reached approval")
local user_line = structure.parse(edited).headings[1].line
vim.api.nvim_buf_set_lines(edited, user_line, user_line + 1, false, { "", "Edited previously sent prompt" })
yap.answer_approval(edited, false)
settle(edited)
assert(state.awaiting[edited], th.lines(edited))
document.append_message(edited, "user", { "second" })
assert(not yap.send(edited), "history edited during streaming was accepted")

local path = vim.api.nvim_buf_get_name(buf)
vim.api.nvim_buf_delete(buf, { force = true })
yap.open(path)
local reopened = vim.api.nvim_get_current_buf()
assert(reopened ~= buf and vim.b[reopened].yap_provider == "acp")
assert(not yap.send(reopened), "reopened ACP transcript should not start a new agent silently")

local image = open()
local photo = vim.fn.tempname() .. ".png"
local png =
  vim.base64.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2nS0AAAAASUVORK5CYII=")
local fd = assert(vim.uv.fs_open(photo, "wx", 384))
assert(vim.uv.fs_write(fd, png, 0) == #png)
vim.uv.fs_close(fd)
document.append_message(image, "user", { "image", photo })
assert(yap.send(image), "ACP image prompt did not start")
settle(image)
assert(state.awaiting[image] and th.lines(image):find("Received image", 1, true), th.lines(image))
