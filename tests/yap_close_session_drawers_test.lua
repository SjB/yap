-- yap-test: mock_close
-- E2E: close_session closes the session's drawers too. When the scratch
-- notes or the live tool tail drawer is open, "close the session" must not
-- leave the user stranded in a drawer window: the session's own window is
-- the one that survives (landing on a normal/alternate buffer) and the
-- drawer windows close. The notes draft survives in its buffer; the tail is
-- wiped with its session (see yap_leave_session_test).
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })

local function set_prompt(b, text)
  local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
  for i = #lines, 1, -1 do
    if lines[i] == "# @user" then
      vim.api.nvim_buf_set_lines(b, i, -1, false, { text })
      return
    end
  end
end

local buf = yap.new()
set_prompt(buf, "when you are done, close the session")
local path = vim.api.nvim_buf_get_name(buf)

-- Open both drawers before sending.
yap.scratch_toggle(buf)
local scratch = vim.b[buf].yap_scratch
yap.live(buf)
local tail = require("harness.client.audit").view(buf).bufnr

yap.send(buf)

local closed = vim.wait(30000, function()
  return not vim.api.nvim_buf_is_valid(buf)
end, 50)
assert(closed, "session buffer not closed when drawers are open")
assert(vim.fn.filereadable(path) == 1, "session file deleted (should be saved, not deleted)")

-- The drawer windows are gone: the user is not left staring at notes/tail.
assert(#vim.fn.win_findbuf(scratch) == 0, "scratch drawer window survived close_session")
assert(not vim.api.nvim_buf_is_valid(tail) or #vim.fn.win_findbuf(tail) == 0, "tail drawer window survived close_session")

-- The notes draft survives in its buffer; the tail is wiped with its session.
assert(vim.api.nvim_buf_is_valid(scratch), "scratch notes draft was discarded")
assert(not vim.api.nvim_buf_is_valid(tail), "tail buffer outlived its session")

-- The surviving window is not a drawer.
local cur = vim.api.nvim_get_current_buf()
assert(cur ~= scratch and cur ~= tail, "close_session landed on a drawer buffer")
assert(not vim.b[cur].yap and not vim.b[cur].yap_scratch_notes, "close_session landed on a yap buffer")

print("OK close_session drawers")
