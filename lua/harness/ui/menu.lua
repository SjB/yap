-- Right-click popup menu additions.
--
-- Menus are global: there is no buffer-local menu. The session verbs are
-- therefore defined once and revealed by a MenuPopup handler only while the
-- menu opens over a yap session buffer (vim.b[buf].yap). Each action re-checks
-- the buffer as defense in depth, so a right-click anywhere else is a no-op.
-- The visual "Explain selection" entry is intentionally global: it evaluates
-- any buffer's selection through :YapEval.

local M = {}

-- Flat normal-mode verbs, one top-level PopUp item each (the same shape as the
-- Neovim defaults), so a disabled verb simply does not appear in the popup and
-- each can be enabled/disabled independently. Priorities keep them at the top
-- in action order; the defaults use 500. `path` is the Vim menu name with its
-- accelerator and escaped spaces; `fn` names a no-op-guarded method on M.
local VERBS = {
  { pri = "1.10", path = [[PopUp.&Send]], fn = "send" },
  { pri = "1.20", path = [[PopUp.Sto&p]], fn = "stop" },
  { pri = "1.30", path = [[PopUp.Change\ &Model]], fn = "change_model" },
  { pri = "1.40", path = [[PopUp.S&cratch]], fn = "scratch" },
  { pri = "1.50", path = [[PopUp.&Guard\ Board]], fn = "guard_board" },
  { pri = "1.60", path = [[PopUp.&Live\ Tool\ Output]], fn = "live" },
  { pri = "1.70", path = [[PopUp.S&ymbols]], fn = "symbols" },
}

local function session_buf()
  local buf = vim.api.nvim_get_current_buf()
  if buf ~= 0 and vim.api.nvim_buf_is_valid(buf) and vim.b[buf].yap then
    return buf
  end
  return nil
end

local function run_session(fn)
  local buf = session_buf()
  if buf then
    fn(buf)
  end
end

-- The session verbs, each a no-op outside a session buffer. A menu action runs
-- with the right-clicked buffer current (mousemodel popup_setpos has already
-- focused it), so the current-buffer guard below is authoritative.
function M.send()
  run_session(function(buf)
    require("harness").send(buf)
  end)
end
function M.stop()
  run_session(function(buf)
    require("harness").stop(buf, { focus = true })
  end)
end
function M.change_model()
  run_session(function()
    require("harness").change_model()
  end)
end
function M.scratch()
  run_session(function(buf)
    require("harness").scratch_toggle(buf)
  end)
end
function M.guard_board()
  run_session(function()
    require("harness").guard()
  end)
end
function M.live()
  run_session(function(buf)
    require("harness").live(buf)
  end)
end
function M.symbols()
  run_session(function(buf)
    require("harness").symbols(buf)
  end)
end

--- Enable or disable every session verb in one batch of Ex commands.
local function set_verbs(enabled)
  local op = enabled and "enable" or "disable"
  local parts = {}
  for _, verb in ipairs(VERBS) do
    parts[#parts + 1] = ("nmenu %s %s"):format(op, verb.path)
  end
  vim.cmd(table.concat(parts, "\n"))
end

--- Reflect the current buffer in the menu: reveal the verbs only over a
--- session buffer. Runs on MenuPopup; also the post-setup default. Exposed so
--- tests can drive it without synthesizing a right-click.
function M.sync()
  set_verbs(session_buf() ~= nil)
end

function M.setup()
  local group = vim.api.nvim_create_augroup("YapMenu", { clear = true })
  local parts = {}
  for _, verb in ipairs(VERBS) do
    parts[#parts + 1] = ("nnoremenu %s %s <Cmd>lua require('harness.ui.menu').%s()<CR>"):format(
      verb.pri,
      verb.path,
      verb.fn
    )
  end
  parts[#parts + 1] = [[vnoremenu 1.5 PopUp.&Explain\ selection :'<,'>YapEval<CR>]]
  vim.cmd(table.concat(parts, "\n"))

  -- Hidden everywhere by default; the MenuPopup handler below reveals them
  -- only for a menu about to open over a session buffer.
  M.sync()

  vim.api.nvim_create_autocmd("MenuPopup", {
    group = group,
    pattern = "*",
    callback = M.sync,
  })
end

return M
