-- Shared helpers for window-chrome expressions (winbar/statusline), used by
-- the guard board and the live tool tail. Both render a title plus a subject
-- on the left of a window-local 'winbar' and a shortcut line in the
-- 'statusline'; these helpers keep the %-escaping and the statusline-window
-- lookup in one place.

local M = {}

--- Double a literal `%` so it cannot start a statusline format item.
function M.esc(text)
  return (text or ""):gsub("%%", "%%%%")
end

--- Wrap `text` in a `%#group#…%*` highlight segment.
function M.segment(text, group)
  return "%#" .. group .. "#" .. M.esc(text) .. "%*"
end

--- The window a 'winbar'/'statusline' expression is being evaluated for, and
--- the buffer it shows. `default_buf` is the buffer to assume when Neovim
--- supplies no statusline window (the expression was called directly).
function M.target(default_buf)
  local win = tonumber(vim.g.statusline_winid)
  if win and vim.api.nvim_win_is_valid(win) then
    return win, vim.api.nvim_win_get_buf(win)
  end
  return nil, default_buf
end

return M
