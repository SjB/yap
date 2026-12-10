-- yap-test:
-- The overview island's interior shape, in one place. Every other test that
-- reads the island asserts its *content* (ids, counts, glyphs), never its
-- spacing; this file owns the layout invariant — a left cap wrapping exactly
-- one cell of inset around chips joined by a single `│`. The cap's flush
-- position at the text edge is checked against the gutter separately in
-- yap_winbar_resize_test.lua.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local icons = require("harness").config.icons
local state = require("harness.state")
vim.o.columns = 200

local buf = yap.new({ provider = "mock", model = "m1" })
local other = vim.api.nvim_create_buf(false, true)
vim.b[other].yap = true
state.sessions[other] = true
state.awaiting[other] = true

local rendered =
  vim.api.nvim_eval_statusline(yap.winbar(buf), { winid = 0, use_winbar = true, maxwidth = 200 }).str
local id = vim.fn.fnamemodify(vim.b[buf].yap_path, ":h:t")
local l, r = icons.cap_l, icons.cap_r
local ls = assert(rendered:find(l, 1, true), "left cap missing: " .. rendered)
local rs = assert(rendered:find(r, ls, true), "right cap missing: " .. rendered)
-- One cell of inset inside each cap, and the id is the first chip.
assert(rendered:sub(ls + #l, ls + #l) == " ", "no inset after the left cap: " .. rendered)
assert(rendered:sub(rs - 1, rs - 1) == " ", "no inset before the right cap: " .. rendered)
assert(rendered:sub(ls + #l + 1, ls + #l + #id) == id, "id is not the island's first chip: " .. rendered)
-- Chips are joined by one divider, never a doubled gap.
assert(rendered:find(" │ ", ls + #l, true), "chips not divided by │: " .. rendered)
assert(not rendered:sub(ls, rs):find("  ", 1, true), "double spacing inside the island: " .. rendered)

-- Auto-accept adds a label outside the island, never changing its interior.
state.auto_accept[buf] = true
local guarded =
  vim.api.nvim_eval_statusline(yap.winbar(buf), { winid = 0, use_winbar = true, maxwidth = 200 }).str
local gs = assert(guarded:find(l, 1, true))
local ge = assert(guarded:find(r, gs, true))
assert(guarded:sub(gs, ge + #r - 1) == rendered:sub(ls, rs + #r - 1), "auto-accept changed the island layout")

print("OK winbar_island")
