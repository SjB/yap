-- yap-test: slow mock_slow
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK, notify_done = false })

local function cursor(row)
  vim.api.nvim_win_set_cursor(0, { row, 0 })
end
local function wait_done(buf, matches)
  assert(
    vim.wait(15000, function()
      local t = th.lines(buf)
      return not yap.is_running(buf) and t:find(matches, 1, true) ~= nil
    end, 50),
    "turn did not finish: " .. th.lines(buf)
  )
end
local function heading(buf, name)
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line == "# @" .. name then
      return i
    end
  end
end
local function hint(buf, row)
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })
  local parts = {}
  for _, mark in ipairs(marks) do
    for _, chunk in ipairs(mark[4].virt_text or {}) do
      parts[#parts + 1] = chunk[1]
    end
  end
  return table.concat(parts)
end

local owner = yap.new()
yap.scratch_toggle(owner)
local scratch = vim.api.nvim_get_current_buf()
assert(vim.bo[scratch].filetype == "markdown", "notes should be markdown")
assert(vim.wo.spell, "notes window needs spell checking")
assert(vim.fn.maparg("<C-CR>", "n", false, true).buffer == 1, "notes need template picker")
assert(vim.fn.maparg("<C-s>", "x", false, true).buffer ~= 1, "visual mode should have no selection send")
vim.api.nvim_buf_set_lines(scratch, 0, -1, false, {
  "# @steer",
  "next turn",
  "",
  "# @queue",
  "queue one",
  "# @user",
  "queue two",
})
require("harness.client.scratch").refresh(scratch)
assert(vim.bo[scratch].buftype == "", "scratch should be file-backed")
assert(not th.lines(scratch):find("uncommitted", 1, true), "virtual state label leaked into file")
assert(hint(scratch, 4) == "  · uncommitted", "queue draft has no state label: " .. hint(scratch, 4))
assert(vim.fn.foldlevel(6) == 1, "unknown heading incorrectly ended queue fold")
-- Sending the steer while idle dispatches it, even with queue filled.
cursor(2)
yap.scratch_send(scratch)
wait_done(owner, "next turn")
assert(th.lines(scratch):find("# @queue\nqueue one\n# @user\nqueue two", 1, true), "steer send ate queue")
assert(not th.lines(scratch):find("# @steer\nnext turn", 1, true), "steer was not consumed")
assert(
  not table.concat(vim.fn.readfile(require("harness.path").notes_path(owner)), "\n"):find("next turn", 1, true),
  "consumed steer survived on disk"
)
assert(th.lines(scratch):find("# @steer\n# @queue", 1, true) == nil, "consuming steer welded headings")

-- Queue text is not enough to trigger a send: it must be authorised by <C-s>.
vim.api.nvim_buf_set_lines(owner, -1, -1, false, { "ordinary turn" })
assert(yap.send(owner), "initial send failed")
wait_done(owner, "ordinary turn")
assert(th.lines(scratch):find("queue one", 1, true), "unarmed queue disappeared")
assert(not th.lines(owner):find("queue one", 1, true), "unarmed queue auto-sent")

vim.api.nvim_buf_set_lines(owner, -1, -1, false, { "start an in-flight turn" })
assert(yap.send(owner), "running send failed")
assert(
  vim.wait(2000, function()
    return yap.is_running(owner)
  end),
  "turn not running"
)
cursor(heading(scratch, "queue") + 1)
yap.scratch_send(scratch)
assert(
  hint(scratch, heading(scratch, "queue")) == "  · scheduled",
  "armed queue has no state label: " .. hint(scratch, heading(scratch, "queue"))
)
-- Editing the queue after the keypress retracts the authorization, so the
-- sent text is only ever the text <C-s> saw.
vim.api.nvim_buf_set_lines(
  scratch,
  heading(scratch, "queue"),
  -1,
  false,
  { "edited queue", "# @user", "kept as content", "<!-- yap:tool -->" }
)
vim.api.nvim_exec_autocmds("TextChanged", { buffer = scratch })
assert(not vim.b[scratch].yap_queue_armed, "editing queue did not disarm")
assert(hint(scratch, heading(scratch, "queue")) == "  · uncommitted", "edited queue lost draft label")
-- Re-arming accepts the revision, which comes from the live buffer, not the file.
cursor(heading(scratch, "queue") + 1)
yap.scratch_send(scratch)
assert(vim.b[scratch].yap_queue_armed, "revised queue was not re-armed")
assert(
  vim.wait(16000, function()
    local t = th.lines(owner)
    return t:find("kept as content", 1, true) and not yap.is_running(owner)
  end, 50),
  "armed queue did not send: " .. th.lines(owner)
)
assert(not th.lines(owner):find("queue one", 1, true), "armed queue sent stale text")
assert(th.lines(owner):find("edited queue", 1, true), "edited queue was not sent")
assert(th.lines(owner):find("\\# @user\nkept as content", 1, true), "pasted role heading split the queued message")
assert(th.lines(owner):find("\\<!-- yap:tool -->", 1, true), "pasted marker became a tool region")
assert(th.lines(scratch):find("# @queue\n?$"), "queue was not cleared")
assert(th.lines(scratch):find("# @steer\n# @queue", 1, true) == nil, "queue clear lost section spacing")

-- A second <C-s> disarms the queue without removing its draft; a third
-- <C-s> arms it again, with the same live text.
vim.api.nvim_buf_set_lines(owner, -1, -1, false, { "toggle an in-flight queue" })
assert(yap.send(owner))
vim.api.nvim_buf_set_lines(scratch, heading(scratch, "queue"), -1, false, { "keep this draft" })
cursor(heading(scratch, "queue") + 1)
yap.scratch_send(scratch)
assert(vim.b[scratch].yap_queue_armed, "queue was not armed for toggle")
yap.scratch_send(scratch)
assert(not vim.b[scratch].yap_queue_armed, "second send did not disarm queue")
assert(hint(scratch, heading(scratch, "queue")) == "  · uncommitted", "disarmed queue lost draft label")
wait_done(owner, "toggle an in-flight queue")
vim.wait(100)
assert(not th.lines(owner):find("keep this draft", 1, true), "disarmed queue was sent")
assert(th.lines(scratch):find("keep this draft", 1, true), "disarming removed queue draft")

-- Re-arm the same draft during another turn.
vim.api.nvim_buf_set_lines(owner, -1, -1, false, { "rearm an in-flight queue" })
assert(yap.send(owner))
yap.scratch_send(scratch)
assert(vim.b[scratch].yap_queue_armed, "third send did not re-arm queue")
yap.scratch_send(scratch)
assert(not vim.b[scratch].yap_queue_armed, "re-armed queue could not be disarmed")
wait_done(owner, "rearm an in-flight queue")
vim.wait(100)
assert(not th.lines(owner):find("keep this draft", 1, true), "retracted re-arm was sent")

-- Clearing an armed queue before the turn ends cancels the follow-up.
vim.api.nvim_buf_set_lines(owner, -1, -1, false, { "one more in-flight turn" })
assert(yap.send(owner))
vim.api.nvim_buf_set_lines(scratch, heading(scratch, "queue"), -1, false, { "to be cancelled" })
cursor(heading(scratch, "queue") + 1)
yap.scratch_send(scratch)
vim.api.nvim_buf_set_lines(scratch, heading(scratch, "queue"), -1, false, { "" })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = scratch })
assert(not vim.b[scratch].yap_queue_armed, "clearing queue did not disarm")
wait_done(owner, "one more in-flight turn")
vim.wait(100)
assert(not yap.is_running(owner), "cancelled queue auto-sent")
assert(not th.lines(owner):find("to be cancelled", 1, true), "cancelled queue reached transcript")

-- A stop must not launch an authorized follow-up either; its draft remains.
vim.api.nvim_buf_set_lines(owner, -1, -1, false, { "stop this turn" })
assert(yap.send(owner))
vim.api.nvim_buf_set_lines(scratch, heading(scratch, "queue"), -1, false, { "save for later" })
cursor(heading(scratch, "queue") + 1)
yap.scratch_send(scratch)
assert(vim.b[scratch].yap_queue_armed, "queue was not armed")
yap.stop(owner)
th.wait_until(function()
  return not yap.is_running(owner)
end, "turn did not stop", 5000, 50)
vim.wait(100)
assert(not vim.b[scratch].yap_queue_armed, "stop left queue armed")
assert(not yap.is_running(owner), "stop auto-sent follow-up")
assert(
  th.lines(scratch):find("save for later", 1, true),
  "stop lost queue draft: " .. th.lines(scratch) .. "\nowner: " .. th.lines(owner)
)
-- A session closed with :bd keeps its scratch: the next <C-s> loads the
-- session again and dispatches, instead of silently doing nothing.
local scratch_win = vim.fn.win_findbuf(scratch)[1]
if not scratch_win then
  yap.scratch_toggle(owner)
  scratch_win = vim.fn.win_findbuf(scratch)[1]
end
vim.api.nvim_set_current_win(scratch_win)
vim.api.nvim_buf_set_lines(scratch, heading(scratch, "queue"), -1, false, { "draft survives the close" })
cursor(heading(scratch, "queue") + 1)
vim.cmd("bdelete! " .. owner)
assert(not vim.api.nvim_buf_is_loaded(owner), "precondition: :bd unloads the session")
assert(vim.b[owner].yap_scratch == nil, "precondition: :bd drops the buffer-local tie")
yap.scratch_send(scratch)
assert(vim.api.nvim_buf_is_loaded(owner), "send did not reload the closed session")
wait_done(owner, "draft survives the close")
assert(th.lines(owner):find("draft survives the close", 1, true), "queued message lost after :bd")

require("harness.state").steer[owner] = "pending"
vim.api.nvim_buf_delete(owner, { force = true })
assert(require("harness.state").steer[owner] == nil, "wipe leaked pending steer")
print("OK scratch section dispatch, markdown, hints and deferred queue")
