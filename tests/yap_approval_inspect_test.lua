-- yap-test: mock_approval
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local chat = yap.new()
vim.api.nvim_buf_set_lines(chat, -1, -1, false, { "try a push" })

local notifications = {}
local old_notify = vim.notify
vim.notify = function(msg, level, opts)
  notifications[#notifications + 1] = { msg = msg, level = level, opts = opts }
end

local state = require("harness.state")
local guard = require("harness.ui.guard")
yap.send()
th.wait_until(function()
  return state.pending_approvals[chat] ~= nil
end, "approval did not park the turn")

-- The notification must be unmistakable but lean: ERROR level, a dedicated
-- title and shield icon, and no full call — that belongs in the board and
-- audit, never a modal confirm().
local function approval_notice()
  for _, n in ipairs(notifications) do
    if n.opts and n.opts.title == "yap approval required" then
      return n
    end
  end
end
local notice = approval_notice()
assert(notice, "no approval notification fired")
assert(notice.level == vim.log.levels.ERROR, "approval notification not ERROR level")
assert(notice.opts.icon == yap.config.icons.approval, "approval notification missing shield icon")
assert(not notice.msg:find("git push", 1, true), "notification should not dump the full call")
assert(notice.msg:find("needs approval", 1, true), "notification should state approval is required")
assert(not notice.msg:find("Run, Deny or Inspect", 1, true), "notification should not contain instructions")
assert(not notice.msg:find("guard", 1, true), "notification should not reference the guard board")

-- The board lists the parked approval with its decoded command and reason.
guard.toggle()
local board = vim.api.nvim_get_current_buf()
assert(board == guard.buf(chat), "guard board did not open")
local text = th.lines(board)
assert(text:find("git push", 1, true), "board missing approval command")
assert(
  text:find("git push --force origin main · publishes to a remote", 1, true),
  "compact reason must accompany the command"
)
local collapsed_count = vim.api.nvim_buf_line_count(board)
vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
assert(vim.api.nvim_buf_line_count(board) == collapsed_count + 2, "Tab did not reveal command and full approval reason")
assert(th.lines(board):find("git push", 1, true), "Tab hid the command")
guard.toggle() -- close (defer)

-- Inspect focuses the session's tool region without touching the parked
-- approval: it navigates the session, never a modal or the audit log.
guard.toggle()
board = guard.buf(chat)
assert(vim.api.nvim_buf_line_count(board) == collapsed_count + 2, "reopen forgot expanded reason")
vim.api.nvim_feedkeys("za", "mtx", false)
assert(vim.api.nvim_buf_line_count(board) == collapsed_count, "za did not collapse full reason")
guard.touch()
assert(vim.api.nvim_buf_line_count(board) == collapsed_count, "refresh forgot collapsed reason")
assert(
  th.lines(board):find("git push --force origin main · publishes to a remote", 1, true),
  "collapse lost compact reason"
)
local row_line
for i, l in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
  if l:find("git push", 1, true) then
    row_line = i
    break
  end
end
assert(row_line, "approval row not found on the board")
vim.api.nvim_win_set_cursor(0, { row_line, 0 })
vim.api.nvim_feedkeys("i", "mtx", false)
assert(vim.api.nvim_get_current_buf() == chat, "Inspect did not focus the session")
assert(state.pending_approvals[chat] ~= nil, "Inspect cleared the pending approval")

-- Deny continues the turn.
yap.answer_approval(chat, false)
assert(state.pending_approvals[chat] == nil, "Deny left the approval pending")
th.wait_until(function()
  return th.lines(chat):find("Denied as requested.", 1, true)
end, "turn did not continue after denial")

vim.notify = old_notify
print("OK approval inspect")
