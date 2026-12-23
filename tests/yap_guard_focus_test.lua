local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ plugin = true, model_groups = th.MOCK })
local state = require("harness.state")
local guard = require("harness.ui.guard")
local a = yap.new({ provider = "mock", model = "m1" })
local b = yap.new({ provider = "mock", model = "m1" })
local function park(buf, id, reason)
  state.running[buf] = {}
  state.pending_approvals[buf] = {
    id = id,
    tool = "bash",
    command = vim.json.encode({ command = "echo " .. id }),
    reason = reason,
    ts = os.date("%Y-%m-%dT%H:%M:%S"),
  }
end
park(a, "first", "park-a")
park(b, "second", "park-b")
guard.record_result(a, { id = "h", tool = "bash", command = '{"command":"echo ha"}', reason = "hist-a" }, false)
guard.record_result(b, { id = "hb", tool = "bash", command = '{"command":"echo hb"}', reason = "hist-b" }, false)

guard.toggle(a)
local board_a = guard.buf(a)
local text_a = th.lines(board_a)
assert(text_a:find("echo first", 1, true), "A board missing own pending row")
assert(text_a:find("echo second", 1, true), "A board missing global B pending row")
local function expand_histories(buf)
  local headings = {}
  local text = th.lines(buf)
  assert(not text:find("bash echo ha", 1, true) and not text:find("bash echo hb", 1, true), "history must default hidden")
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if line:find("Recent approvals · 1", 1, true) then
      headings[#headings + 1] = i
    end
  end
  assert(#headings == 2, "expected two history headings with count 1")
  for i = #headings, 1, -1 do
    vim.api.nvim_win_set_cursor(0, { headings[i], 0 })
    vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mtx", false)
  end
  guard.touch()
  text = th.lines(buf)
  assert(text:find("bash echo ha", 1, true) and text:find("bash echo hb", 1, true), "expanded global history missing after refresh")
end
local first = assert(text_a:find("echo first", 1, true) and (function()
  for i, l in ipairs(vim.api.nvim_buf_get_lines(board_a, 0, -1, false)) do
    if l:find("echo first", 1, true) then
      return i
    end
  end
end)())
assert(vim.api.nvim_win_get_cursor(0)[1] == first, "initial toggle did not focus first approval")
assert(vim.fn.foldclosed(first) == -1, "parked approval should never fold")
expand_histories(board_a)
vim.api.nvim_win_set_cursor(0, { first, 0 })
vim.api.nvim_feedkeys("a", "mtx", false)
assert(state.auto_accept[a] == true and state.auto_accept[b] ~= true, "a was not scoped to A")

-- B has its own board buffer but the same global navigation set.
guard.toggle(b) -- close the visible A projection, regardless of invoking owner
guard.toggle(b) -- open B
local board_b = guard.buf(b)
assert(board_b ~= board_a and th.lines(board_b):find("echo second", 1, true), "B board did not open independently")
expand_histories(board_b)
assert(th.lines(board_b):find("bash echo ha", 1, true), "A history missing from B projection")
vim.api.nvim_feedkeys("[a", "mtx", false)
assert(vim.api.nvim_get_current_buf() == board_b, "[a moved outside the owning board")
guard.toggle(b)
print("OK guard focus")
