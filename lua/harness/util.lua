local M = {}

--- 1234 -> "1.2k", 1234567 -> "1.2m"; exact integers drop the decimal.
function M.fmt_tokens(n)
  local value, suffix
  if n >= 1000000 then
    value, suffix = n / 1000000, "m"
  elseif n >= 1000 then
    value, suffix = n / 1000, "k"
  else
    return tostring(n)
  end
  if value == math.floor(value) then
    return string.format("%d%s", value, suffix)
  end
  return string.format("%.1f%s", value, suffix)
end

--- Redraw the statusline/winbar, ignoring a CTRL-C that lands mid-command.
--- Nvim turns an interrupt that arrives while a command runs into an error
--- ("Keyboard interrupt") and clears got_int, so a cosmetic redraw fired from
--- a timer or a scheduled callback would otherwise throw out of the event
--- loop whenever the key arrives at the wrong microsecond. Anything else is a
--- real error and still propagates.
function M.redraw_status()
  local guard = package.loaded["harness.ui.guard"]
  if guard then
    guard.request_refresh()
  end
  local ok, err = pcall(vim.cmd.redrawstatus)
  if not ok and not tostring(err):find("Keyboard interrupt", 1, true) then
    error(err)
  end
end

--- Trim the blank (whitespace-only) lines at both ends of `lines` in place
--- and return it. The single implementation of "the message body without the
--- blank lines around it": a body's leading/trailing padding is presentation,
--- never content, so every body reader trims the same way.
--- Also returns the 1-based range that survived (0, 0 when everything was
--- blank), so a caller holding line numbers — a text object selecting a range
--- — maps the trim back without rescanning.
---@param lines string[]
---@return string[], integer, integer
function M.trim_blank(lines)
  local first, last = 1, #lines
  while first <= last and lines[first]:match("^%s*$") do
    first = first + 1
  end
  while last >= first and lines[last]:match("^%s*$") do
    last = last - 1
  end
  local n = last - first + 1
  if first > 1 or n ~= #lines then
    -- Shift down in place: callers keep their reference, and removing the
    -- leading run this way is O(n) rather than one table.remove(x, 1) per line.
    for i = 1, n do
      lines[i] = lines[first + i - 1]
    end
    for i = #lines, n + 1, -1 do
      lines[i] = nil
    end
  end
  if n == 0 then
    return lines, 0, 0
  end
  return lines, first, last
end

--- How many empty lines `lines` ends with. Strictly empty, not whitespace-only
--- like trim_blank: the append paths separate chunks with a real blank line,
--- and a line of spaces at the end is content the user typed.
function M.ends_blank(lines)
  local n = #lines
  local i = n
  while i > 0 and lines[i] == "" do
    i = i - 1
  end
  return n - i
end

--- Human elapsed time from a second count: "42s", "3m", "2h5m", "5d".
--- `opts.compact` switches to the cache-age ladder :checkhealth reports —
--- rounded thresholds (90s/90m/2d) and whole units only ("5h", "3d") — so a
--- cache file's age does not churn between "1h30m" and "2h".
function M.since(sec, opts)
  if opts and opts.compact then
    if sec < 90 then
      return math.max(sec, 0) .. "s"
    elseif sec < 5400 then
      return math.floor(sec / 60) .. "m"
    elseif sec < 172800 then
      return math.floor(sec / 3600) .. "h"
    end
    return math.floor(sec / 86400) .. "d"
  end
  if sec < 60 then
    return string.format("%ds", sec)
  end
  if sec < 3600 then
    return string.format("%dm", math.floor(sec / 60))
  end
  if sec < 86400 then
    return string.format("%dh%dm", math.floor(sec / 3600), math.floor(sec % 3600 / 60))
  end
  return string.format("%dd", math.floor(sec / 86400))
end

--- Find a buffer by name, or create one (unlisted) with that name.
--- Reuse comes first: naming a fresh buffer identically to a leftover
--- would E95 (the session buffer may have been wiped and reopened). Returns
--- the buffer and whether it was freshly created. bufname() preserves the
--- display name; nvim_buf_get_name() would expand plain labels to cwd paths.
function M.find_or_create_buffer(name, listed, scratch)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.fn.bufname(b) == name then
      return b, false
    end
  end
  local b = vim.api.nvim_create_buf(listed, scratch)
  vim.api.nvim_buf_set_name(b, name)
  return b, true
end

--- Run `fn` with 'winfixbuf' cleared on `win`, then restore its prior value.
--- The option pins a window to its buffer, so any operation that must redirect
--- the window (`:enew`, `:edit`, `nvim_set_current_buf`) would E1513 without
--- this. Clearing it for the span of the call lets the redirect through while
--- a genuinely pinned window (mini.files) stays pinned after.
function M.with_winfixbuf_off(win, fn)
  local fixed = vim.wo[win].winfixbuf
  vim.api.nvim_set_option_value("winfixbuf", false, { win = win, scope = "local" })
  local ok, result = pcall(fn)
  vim.api.nvim_set_option_value("winfixbuf", fixed, { win = win, scope = "local" })
  if not ok then
    error(result, 0)
  end
  return result
end

return M
