local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local menu = require("harness.ui.menu")

-- The session verbs are flat normal-mode items, hidden by default. menu_info
-- keys by display name (no accelerator, plain spaces).
local want = { "Send", "Stop", "Change Model", "Scratch", "Guard Board", "Live Tool Output", "Symbols" }
for _, name in ipairs(want) do
  local info = vim.fn.menu_info("PopUp." .. name)
  assert(info and info.modes == "n", "missing or wrong-mode verb: " .. name)
  assert(info.enabled == false, "session verb should start disabled: " .. name)
end

-- The visual YapEval entry is global and always enabled (never toggled).
local explain = vim.fn.menu_info("PopUp.Explain selection")
assert(explain and explain.modes == "v", "Explain selection entry missing or wrong mode")

local function verb_enabled(name)
  return vim.fn.menu_info("PopUp." .. name).enabled
end

-- The MenuPopup handler reveals the verbs only over a session buffer. Drive
-- the same sync() the autocmd calls, and confirm the autocmd is registered.
assert(#vim.api.nvim_get_autocmds({ event = "MenuPopup", group = "YapMenu" }) == 1, "MenuPopup handler not registered")
menu.sync()
assert(verb_enabled("Send") == false, "verbs enabled over a non-session buffer")

local buf = yap.new()
menu.sync()
for _, name in ipairs(want) do
  assert(verb_enabled(name) == true, "verb not enabled over a session buffer: " .. name)
end

-- Back in an ordinary buffer they are hidden again.
vim.cmd("enew")
vim.api.nvim_buf_set_name(0, vim.fn.tempname())
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "plain text" })
menu.sync()
for _, name in ipairs(want) do
  assert(verb_enabled(name) == false, "verb stayed enabled after leaving the session: " .. name)
end

-- Actions no-op outside a session and dispatch inside one.
local calls = {}
yap.send = function()
  calls.send = true
end
yap.stop = function()
  calls.stop = true
end
yap.change_model = function()
  calls.change_model = true
end
yap.scratch_toggle = function()
  calls.scratch = true
end
yap.guard = function()
  calls.guard = true
end
yap.live = function()
  calls.live = true
end
yap.symbols = function()
  calls.symbols = true
end

menu.send()
menu.stop()
menu.change_model()
menu.scratch()
menu.guard_board()
menu.live()
menu.symbols()
assert(vim.tbl_count(calls) == 0, "an action dispatched outside a session: " .. vim.inspect(calls))

vim.api.nvim_set_current_buf(buf)
menu.send()
menu.stop()
menu.change_model()
menu.scratch()
menu.guard_board()
menu.live()
menu.symbols()
for _, key in ipairs({ "send", "stop", "change_model", "scratch", "guard", "live", "symbols" }) do
  assert(calls[key], "action did not dispatch in a session: " .. key)
end

print("OK menu")
