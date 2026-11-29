-- A transient failure being retried advertises itself with the backoff icon
-- left of the running beacon: seconds of silence before the first token
-- otherwise read as a hang. stream.lua sets state.retrying on the `retry` event
-- and clears it when the retried attempt produces its first text (or ends), so
-- the icon follows state alone.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local icons = require("harness").config.icons
local state = require("harness.state")
local spinner = require("harness.ui.spinner")

local buf = yap.new({ provider = "mock", model = "m1" })

local function winbar_at(cols)
  vim.cmd("vsplit")
  vim.api.nvim_win_set_width(0, cols)
  local wb = yap.winbar(buf)
  vim.cmd("close")
  return wb
end

-- Render a window's own winbar option with that window as the target, so the
-- active/inactive split is decided by whether the window is current — exactly
-- as Neovim draws it for an unfocused window.
local function render_for(win)
  return vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true, maxwidth = 200 }).str
end

-- Idle: no backoff icon.
assert(not winbar_at(60):find(icons.retry, 1, true), "backoff icon while idle")

-- Streaming and backing off: the icon sits left of the running beacon.
state.running[buf] = {}
spinner.begin(buf)
state.retrying[buf] = { attempt = 1, of = 3 }
local wb = winbar_at(60)
local glyph = spinner.glyph() -- the same cached frame the bar rendered
local retry_at, beacon_at = wb:find(icons.retry, 1, true), wb:find(glyph, 1, true)
assert(retry_at, "backoff icon missing while retrying: " .. wb)
assert(beacon_at, "running beacon missing: " .. wb)
assert(retry_at < beacon_at, "backoff icon not left of the running beacon: " .. wb)

-- The retried attempt started producing text: gone.
state.retrying[buf] = nil
assert(not winbar_at(60):find(icons.retry, 1, true), "backoff icon outlived the step")

-- An inactive window keeps it too: the session is busy, just not in view.
local win = vim.fn.win_findbuf(buf)[1]
state.retrying[buf] = { attempt = 2, of = 3 }
vim.api.nvim_set_current_win(win)
vim.cmd("belowright new") -- a second window holds the focus; the session is now inactive
assert(vim.api.nvim_get_current_win() ~= win, "session window should be inactive")
local inactive = render_for(win)
assert(inactive:find(icons.retry, 1, true), "backoff icon hidden in an inactive window: " .. inactive)
vim.cmd("close")
state.retrying[buf] = nil

state.running[buf] = nil
spinner.cancel(buf)
print("OK winbar_retry")
