-- A stale or invalid g:statusline_winid must not move the winbar's state
-- icon out of the gutter. The winbar is a %! expression: Neovim sets
-- g:statusline_winid while it evaluates that expression and unsets it
-- afterwards, but a call path that leaves a stale id (or zero) behind must
-- fall back to the current window rather than read the gutter from window 0.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local icons = require("harness").config.icons
local state = require("harness.state")
local spinner_frames = require("harness.ui.spinner").spinner_frames

local buf = vim.api.nvim_create_buf(false, true)
local other = vim.api.nvim_create_buf(false, true)
for _, b in ipairs({ buf, other }) do
  vim.b[b].yap = true
  state.sessions[b] = true
end
vim.b[buf].yap_provider = "mock"
vim.b[buf].yap_model = "m1"
state.awaiting[other] = true
state.running[buf] = {}

vim.api.nvim_win_set_buf(0, buf)
vim.wo.number = true
vim.wo.relativenumber = false
vim.wo.signcolumn = "yes:2"
vim.wo.foldcolumn = "0"
vim.wo.statuscolumn = ""
vim.wo.numberwidth = 4

local function icon_col()
  local rendered = vim.api.nvim_eval_statusline(yap.winbar(buf), { winid = 0, use_winbar = true, maxwidth = 200 }).str
  for _, frame in ipairs(spinner_frames) do
    local at = rendered:find(frame, 1, true)
    if at then
      return vim.fn.strdisplaywidth(rendered:sub(1, at - 1))
    end
  end
  local at = rendered:find(icons.running, 1, true) or rendered:find(icons.idle, 1, true)
  assert(at, "state icon missing: " .. rendered)
  return vim.fn.strdisplaywidth(rendered:sub(1, at - 1))
end

local gutter = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
local expected = math.floor((gutter - 1) / 2)
local normal = icon_col()
assert(normal == expected, "state icon not centered in the gutter: " .. normal .. " vs " .. expected)

local saved = vim.g.statusline_winid
vim.g.statusline_winid = 0
local stale = icon_col()
vim.g.statusline_winid = saved
assert(stale == normal, "stale g:statusline_winid moved the state icon: " .. stale .. " vs " .. normal)

print("OK winbar_stale_winid")
