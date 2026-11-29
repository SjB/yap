-- Yap folds are a projection of structural units, not their identity.
-- Extmarks anchor folds through edits/undo. Each window owns its view and
-- explicit open/closed choices. Native folds are observed before replacing
-- changed ranges, so Tab, za/zo/zc and Ex fold commands have the same meaning.
-- Views remain flat: messages in view 1, regions in view 2, none in view 3.

local M = {}

local structure = require("harness.model.structure")
local live_state = require("harness.state")
local view = require("harness.ui.view")
local badge = require("harness.ui.badge")
local HEAD = structure.HEAD
local TOOL_OPEN = structure.TOOL_OPEN
local parse = structure.parse
local extend = structure.extend
local mark_changed = structure.mark_changed
local lower_bound = structure.lower_bound
local tool_region = structure.tool_region

-- The three view levels, bound to <leader>1..3 (the system prompt stays
-- folded in views 1 and 2, open in view 3):
--   1: agent output hidden — only user prompts open
--   2: conversation visible — tool calls, thinking and other display
--      regions folded away
--   3: everything open
M.views = {
  { key = "1", label = "agent output folded" },
  { key = "2", label = "tools & thinking folded" },
  { key = "3", label = "everything open" },
}

-- ─── identity, intent and projection ───────────────────────────────────────

local anchors = vim.api.nvim_create_namespace("yap.fold.regions")
local sessions = {} -- buf -> fold identities and per-window projections
local group = vim.api.nvim_create_augroup("YapFolds", { clear = true })

-- User edits/undo reconcile on a pause, not per keystroke: extmarks and
-- native manual folds already track the edit, so the full O(n) reparse can
-- wait until typing stops. Stream appends are unaffected (they reconcile
-- synchronously via after_append before yielding).
local IDLE_RECONCILE_MS = 150

-- All live fold anchors in one batch: id -> 1-based row. Replacing a
-- per-fold get_extmark_by_id walk with a single get_extmarks call keeps
-- capture() and apply()'s drift check off the O(folds) C round-trip path.
local function extmark_rows(buf)
  local rows = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, anchors, 0, -1, {})) do
    rows[mark[1]] = mark[2] + 1
  end
  return rows
end

-- The installed fold containing the last line: the one with the greatest
-- start line not past the tail. A tail append can only split/remove that
-- one fold, so its intent is the only one that must be captured before the
-- edit (a one-line manual fold is removed when its line is split).
local function tail_installed(w, lastline)
  local best_id, best_start
  for id, rec in pairs(w.installed) do
    if rec.start <= lastline and (best_start == nil or rec.start > best_start) then
      best_id, best_start = id, rec.start
    end
  end
  return best_id, best_start
end

local function capture_one(buf, win, w, id, start)
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
    return
  end
  vim.api.nvim_win_call(win, function()
    if not vim.wo.foldenable then
      return
    end
    if vim.fn.foldlevel(start) > 0 then
      local closed = vim.fn.foldclosed(start)
      if closed == -1 or closed == start then
        w.intent[id] = closed == -1
      end
    end
  end)
end

-- Only actual native folds are observed. Missing/deleted folds are not
-- mistaken for user opens, and disabling folding does not pin everything.
-- With manual folds there is no foldexpr/lazy recomputation to confuse this
-- observation. on_lines sees both native ranges and extmarks AFTER shifting.
local function capture(buf, win, w)
  if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
    return
  end
  local rows = extmark_rows(buf)
  vim.api.nvim_win_call(win, function()
    if not vim.wo.foldenable then
      return
    end
    for id in pairs(w.installed) do
      local row = rows[id]
      if row and vim.fn.foldlevel(row) > 0 then
        local closed = vim.fn.foldclosed(row)
        if closed == -1 or closed == row then
          w.intent[id] = closed == -1
        end
      end
    end
  end)
end

local function state(buf)
  local s = sessions[buf]
  if s then
    return s
  end
  s = { records = {}, windows = {}, default_view = 2, streaming = false }
  sessions[buf] = s
  vim.api.nvim_buf_attach(buf, false, {
    on_lines = function(...)
      -- firstline (0-based index of the first changed OLD line) lets
      -- structure tell a pure tail append from a middle edit. Neovim 0.13
      -- passes ("lines", bufnr, changedtick, firstline, …); earlier versions
      -- pass (bufnr, changedtick, firstline, …).
      local firstline
      if select("#", ...) >= 4 and type(select(1, ...)) == "string" then
        firstline = select(4, ...)
      elseif select("#", ...) >= 3 then
        firstline = select(3, ...)
      end
      mark_changed(buf, firstline)
      -- Native fold intents are observed by capture() right before a rebuild
      -- in apply(), so walking every installed fold on every keystroke here
      -- is pure O(folds) overhead — the dominant typing cost on long
      -- sessions. Document mutations still capture ahead of their edit in
      -- before_change, where a split one-line fold can still be observed.
      -- Arbitrary user edits/undo need reconciliation as well as streaming.
      -- Stream writes call after_append synchronously, before yielding;
      -- this debounced callback is the fallback for other buffer mutations.
      if s.timer then
        s.timer:stop()
        s.timer:close()
        s.timer = nil
      end
      s.timer = vim.defer_fn(function()
        s.timer = nil
        if
          sessions[buf] == s
          and vim.api.nvim_buf_is_valid(buf)
          and s.projected_tick ~= vim.api.nvim_buf_get_changedtick(buf)
        then
          M.reconcile(buf)
        end
      end, IDLE_RECONCILE_MS)
    end,
    on_reload = function()
      structure.clear(buf)
      for _, w in pairs(s.windows) do
        w.rebuild = true
      end
      vim.schedule(function()
        if sessions[buf] == s then
          M.reconcile(buf)
        end
      end)
    end,
    on_detach = function()
      -- An explicit unload discards native folds/extmarks; reinitialize on
      -- load. Merely hiding a session does not detach or discard any state.
      s.detached = true
      if s.timer then
        s.timer:stop()
        s.timer:close()
        s.timer = nil
      end
      structure.clear(buf)
    end,
  })
  return s
end

local function window(s, win)
  if not s.windows[win] then
    s.windows[win] = { view = s.default_view, intent = {}, installed = {}, rebuild = true }
  end
  return s.windows[win]
end

-- A deleted anchor is retained for undo, but never matched while invalid.
-- Copies at the same line get new identities; a pin cannot transfer to them.
local function identify(buf, s, p)
  if s.tick == vim.api.nvim_buf_get_changedtick(buf) then
    return s.folds
  end
  -- One batched nvim_buf_get_extmarks replaces a per-record
  -- get_extmark_by_id walk: s.records holds every fold id ever created
  -- (including invalidated ones retained for undo), so querying one at a time
  -- is O(records) C round-trips per reconcile. The batch returns only live
  -- marks in one call; s.records stays the id→kind map and must not be
  -- pruned, or an undo_restore'd anchor would lose its identity/intent.
  local at = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, anchors, 0, -1, {})) do
    local kind = s.records[mark[1]]
    if kind then
      local row = mark[2] + 1
      at[row] = at[row] or {}
      at[row][kind] = mark[1]
    end
  end
  local all = {}
  for _, u in ipairs(structure.units(p)) do
    local id = at[u.start] and at[u.start][u.kind]
    if not id then
      id = vim.api.nvim_buf_set_extmark(buf, anchors, u.start - 1, 0, {
        end_row = u.start - 1,
        end_col = 1,
        right_gravity = true,
        end_right_gravity = false,
        invalidate = true,
        undo_restore = true,
      })
      s.records[id] = u.kind
    end
    all[#all + 1] = { id = id, kind = u.kind, start = u.start, finish = u.finish }
  end
  s.folds, s.tick = all, vim.api.nvim_buf_get_changedtick(buf)
  return all
end

-- The user-gap notes fold at view 1 like an assistant reply, so only the
-- user prompts stay open. View 2 folds every region, so they are covered by
-- the `region:` rule there; view 3 leaves them open.
local NOTE_REGIONS = {
  ["region:prelude"] = true,
  ["region:tool_output_cleared"] = true,
  ["region:turn_stopped"] = true,
  ["region:session_forked"] = true,
}

local function intended(all, level)
  local list, finish = {}, 0
  for _, b in ipairs(all) do
    local include = level ~= 3 and (b.kind == "message:system" or b.kind == "message:frontmatter")
      or level == 1 and (b.kind == "message:assistant" or NOTE_REGIONS[b.kind])
      or level == 2 and b.kind:sub(1, 7) == "region:"
    -- System material may itself contain regions. Never install overlapping
    -- folds: the enclosing system range already hides that material.
    if include and b.start > finish then
      list[#list + 1], finish = b, b.finish
    end
  end
  return list
end

local function options(win)
  vim.api.nvim_set_option_value("foldmethod", "manual", { win = win, scope = "local" })
  -- foldminlines = 0: even the first complete opener arrives folded
  vim.api.nvim_set_option_value("foldminlines", 0, { win = win, scope = "local" })
  vim.api.nvim_set_option_value(
    "foldtext",
    "v:lua.require'harness.ui.fold'.text()",
    { win = win, scope = "local" }
  )
end

-- A CTRL-C that lands while a fold Ex command runs becomes a "Keyboard
-- interrupt" error (Nvim clears got_int), so a stream flush scheduled from a
-- timer would otherwise throw out of the event loop. The fold projection is
-- cosmetic; anything else still propagates (see util.redraw_status).
local function cmd(ex)
  local ok, err = pcall(vim.cmd, ex)
  if not ok and not tostring(err):find("Keyboard interrupt", 1, true) then
    error(err)
  end
end

local function apply(buf, win, w, list)
  vim.api.nvim_win_call(win, function()
    local saved = vim.fn.winsaveview()
    options(win)
    local wanted = {}
    for _, b in ipairs(list) do
      wanted[b.id] = b
    end
    -- A full rebuild is needed when the window was (re)entered, the view was
    -- reset, an anchor moved (an edit above shifted its line numbers), or a
    -- fold's range drifted — a stream append grows a fold's finish, or
    -- splits the buffer's last line so Neovim shrinks the native fold by one
    -- (the foldlevel of the recorded finish drops to 0). None of the stream
    -- appends move the cursor, so this rebuild stays cursor-free.
    local rebuild = w.rebuild or w.reset or w.restore
    if not rebuild then
      local rows = extmark_rows(buf)
      for id, old in pairs(w.installed) do
        local b = wanted[id]
        if
          rows[id] ~= old.start
          or vim.fn.foldlevel(old.start) ~= 1
          or not b
          or b.start ~= old.start
          or b.finish ~= old.finish
          or vim.fn.foldlevel(b.finish) < 1
        then
          rebuild = true
          break
        end
      end
    end
    if rebuild then
      -- Surviving native opens/closes may have changed since the last edit.
      -- New windows and explicit view resets deliberately have no old set.
      if not w.reset and not w.restore then
        capture(buf, win, w)
      end
      -- Rebuild cursor-free: zE wipes every fold without touching the cursor
      -- or viewport, then each intended fold is re-projected from its
      -- anchored intent. The old path deleted drifted folds one at a time
      -- with `zd`, which requires jumping the cursor to the fold and back on
      -- every flush — that up-and-back was the streaming flicker.
      cmd("normal! zE")
      w.installed = {}
      local parts = {}
      for _, b in ipairs(list) do
        -- :fold creates a closed fold, so only explicitly opened folds need
        -- an extra command; the old :foldclose for every other fold was a
        -- no-op C round-trip per fold on every rebuild. Batching the whole
        -- projection into one `|`-joined Ex command keeps the rebuild off the
        -- O(folds) nvim_exec2 round-trip path as well.
        parts[#parts + 1] = ("%d,%dfold"):format(b.start, b.finish)
        if w.intent[b.id] == true then
          parts[#parts + 1] = ("%dfoldopen"):format(b.start)
        end
        w.installed[b.id] = { start = b.start, finish = b.finish }
      end
      if #parts > 0 then
        cmd(table.concat(parts, " | "))
      end
    else
      -- Nothing moved: only install folds that are new to this window.
      local parts = {}
      for _, b in ipairs(list) do
        if not w.installed[b.id] then
          parts[#parts + 1] = ("%d,%dfold"):format(b.start, b.finish)
          if w.intent[b.id] == true then
            parts[#parts + 1] = ("%dfoldopen"):format(b.start)
          end
          w.installed[b.id] = { start = b.start, finish = b.finish }
        end
      end
      if #parts > 0 then
        cmd(table.concat(parts, " | "))
      end
    end
    w.rebuild, w.reset, w.restore = false, false, false
    vim.fn.winrestview(saved)
    -- A rebuild can fold away the line the cursor was on: a view reset, or a
    -- region that just closed around it. Leave the cursor on the fold header
    -- instead of stranded inside a closed range, where it stays invisible
    -- until the next motion snaps it somewhere.
    local lnum = vim.api.nvim_win_get_cursor(win)[1]
    local start = vim.fn.foldclosed(lnum)
    if start ~= -1 and start ~= lnum then
      vim.api.nvim_win_set_cursor(win, { start, 0 })
    end
  end)
end

function M.reconcile(buf, full, incremental)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local s = state(buf)
  local p = incremental == true and extend(buf) or parse(buf)
  local all = identify(buf, s, p)
  badge.sync(buf)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local w = window(s, win)
    if full then
      w.rebuild = true
    end
    apply(buf, win, w, intended(all, w.view))
  end
  s.projected_tick = vim.api.nvim_buf_get_changedtick(buf)
end

function M.level(win)
  win = win or vim.api.nvim_get_current_win()
  local s = sessions[vim.api.nvim_win_get_buf(win)]
  if not s then
    return 2
  end
  local w = s.windows[win]
  return w and w.view or s.default_view
end

-- View resets affect this window only. A newly created window uses the last
-- selected view as its default, but never inherits another window's opens.
function M.set_view_level(level)
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local s = state(buf)
  local w = window(s, win)
  s.default_view, w.view = level, level
  w.intent, w.rebuild, w.reset = {}, true, true
  apply(buf, win, w, intended(identify(buf, s, parse(buf)), level))
  badge.sync(buf)
end

--- Screen row (1-based) of `lnum`, 0 when it is not displayed.
local function screen_row(win, lnum)
  return vim.fn.screenpos(win, lnum, 1).row
end

--- Open or close one fold and leave the reader where the change expects them.
--- `cursor` is nil for a programmatic reveal (the reader's place is kept),
--- "header" for <Tab> and the region jumps, and "click" for a mouse click.
--- Either of the latter lands the cursor on the header: a close would
--- otherwise leave it on a line the fold now hides, and an open would hand it
--- back to a line the expansion pushed away.
local function anchor(start, finish, open, cursor)
  local win = vim.api.nvim_get_current_win()
  local saved = vim.fn.winsaveview()
  if cursor then
    -- A closed fold is one visual row, so a click has no meaningful column to
    -- land on; <Tab> keeps the column it was on, clamped to the header.
    saved.lnum = start
    saved.col = cursor == "click" and 0
      or math.min(saved.col, math.max(#vim.fn.getline(start) - 1, 0))
    saved.coladd, saved.curswant = 0, saved.col
  end
  cmd(("%dfold%s"):format(start, open and "open" or "close"))
  vim.fn.winrestview(saved)
  if not cursor then
    return
  end
  -- Keep the window when the whole body fits below the header. When it does
  -- not, the header takes the first usable row so a tall region reads
  -- downwards from its top instead of expanding past the reader.
  if open then
    if screen_row(win, start) == 0 or vim.fn.line("w$") < finish then
      cmd("normal! zt")
    end
  elseif screen_row(win, start) == 0 then
    -- The revealed body had scrolled the header away; come back to it.
    cmd("normal! zt")
  end
end

--- Apply an open/close choice to the fold containing `lnum`, using the
--- already-reconciled projection. Returns true when a matching fold was changed.
local function choose(lnum, action, cursor)
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local s = sessions[buf]
  local w = s and s.windows[win]
  if not (w and s.folds) then
    return false
  end
  for _, b in ipairs(intended(s.folds, w.view)) do
    if lnum >= b.start and lnum <= b.finish then
      local open = action == "open" or action == "toggle" and vim.fn.foldclosed(b.start) ~= -1
      w.intent[b.id] = open
      anchor(b.start, b.finish, open, cursor)
      return true
    end
  end
  return false
end

local function act(lnum, action, cursor)
  local buf = vim.api.nvim_get_current_buf()
  M.reconcile(buf)
  choose(lnum, action, cursor)
end

--- Reveal a region. With no `cursor` the reader keeps their place (a skill
--- merge into the folded system block); "header" brings the header into view and
--- puts the cursor on it, which is what the region jumps use.
function M.open(lnum, cursor)
  act(lnum, "open", cursor)
end
function M.toggle(lnum)
  act(lnum, "toggle", "header")
end

--- `<LeftMouse>` follow-through. Like a native click the clicked window takes
--- focus, then the fold opens with its header anchored. Read-only projections
--- (the guard board) own their folds outside the session projection, so they
--- fall back to a plain `:foldopen`.
function M.open_clicked_fold(win, line)
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.api.nvim_set_current_win(win)
  local start = vim.fn.foldclosed(line)
  if start == -1 then
    return -- the fold changed between the press and this command
  end
  if not choose(start, "open", "click") then
    anchor(start, vim.fn.foldclosedend(start), true, "click")
  end
end

--- `<LeftMouse>` expr map: a click on a closed fold opens it, like <Tab>; a
--- click on open content stays native (focus, cursor, drag-select). The open is
--- deferred to <Cmd> because Neovim restores the old cursor after evaluating an
--- expr map, which would leave the header the expansion just anchored behind.
function M.mouse_left()
  local pos = vim.fn.getmousepos()
  local win = pos.winid
  if win == 0 or not vim.api.nvim_win_is_valid(win) or pos.line <= 0 then
    return "<LeftMouse>"
  end
  local start = vim.api.nvim_win_call(win, function()
    return vim.fn.foldclosed(pos.line)
  end)
  if start == -1 then
    return "<LeftMouse>"
  end
  return ("<Cmd>lua require('harness.ui.fold').open_clicked_fold(%d, %d)<CR>"):format(win, start)
end

-- Capture before an edit: Neovim may remove a one-line manual fold when
-- that line is split. After the edit it is too late to recover its native
-- open/closed choice. Document mutations call this before writing. The stream
-- append path passes skip=true: only the tail fold can be split by a tail
-- append, so capturing just it (rather than every installed fold) keeps the
-- per-chunk cost off the O(folds) critical path.
function M.before_change(buf, skip)
  local s = sessions[buf]
  if not s then
    return
  end
  s.streaming = skip == true
  if skip == true then
    local lastline = vim.api.nvim_buf_line_count(buf)
    for win, w in pairs(s.windows) do
      local id, start = tail_installed(w, lastline)
      if id then
        capture_one(buf, win, w, id, start)
      end
    end
  else
    for win, w in pairs(s.windows) do
      capture(buf, win, w)
    end
  end
end

-- Text and its folds are committed before the stream callback yields. The
-- scheduled on_lines fallback subsequently sees identical ranges (a no-op).
function M.after_append(buf, incremental)
  local s = sessions[buf]
  if s then
    s.streaming = false
    if s.projected_tick ~= vim.api.nvim_buf_get_changedtick(buf) then
      M.reconcile(buf, false, incremental)
    end
  end
end

-- BufWinLeave does not fire if another split still shows this buffer.
-- Capture the departing window's native choices before they get replaced.
vim.api.nvim_create_autocmd("BufLeave", {
  group = group,
  callback = function(args)
    local s = sessions[args.buf]
    local win = vim.api.nvim_get_current_win()
    if s and s.windows[win] then
      capture(args.buf, win, s.windows[win])
    end
  end,
})
-- Session return must be synchronous: deferring it permits one unfolded
-- frame before repair. Mark a returning window for rebuild, because Neovim
-- may have restored different native folds while the buffer was hidden.
vim.api.nvim_create_autocmd({ "BufWinEnter", "WinEnter" }, {
  group = group,
  callback = function(args)
    local buf = vim.api.nvim_get_current_buf()
    local s = sessions[buf]
    if s then
      if s.detached then
        sessions[buf] = nil
        s = state(buf)
      end
      local win = vim.api.nvim_get_current_win()
      if args.event == "BufWinEnter" or not s.windows[win] then
        local w = window(s, win)
        w.rebuild, w.restore = true, true
        M.reconcile(buf)
      end
    end
  end,
})
vim.api.nvim_create_autocmd("BufWipeout", {
  group = group,
  callback = function(args)
    M.clear_text(args.buf)
  end,
})
vim.api.nvim_create_autocmd("WinClosed", {
  group = group,
  callback = function(args)
    -- The closed window's handle. `args.win` only exists on 0.13+;
    -- `<afile>` (args.file) carries the same handle on every supported
    -- version, as a string.
    local win = tonumber(args.file)
    if not win then
      return
    end
    for _, s in pairs(sessions) do
      s.windows[win] = nil
    end
  end,
})

-- ─── foldtext ──────────────────────────────────────────────────────────────

--- A long bash call's recorded duration in milliseconds, or nil when the
--- tool fold has none. Keyed by the tool region's start line, like guard
--- decisions.
local function duration_for(p, tool_start)
  local list = p.tool_durations
  local i = lower_bound(list, "tool_start", tool_start)
  if list[i] and list[i].tool_start == tool_start then
    return list[i].ms
  end
  return nil
end

--- Render a millisecond duration as a compact wall-clock label (42s,
--- 1m 05s, 2h 03m).
local function format_duration(ms)
  local s = math.floor(ms / 1000 + 0.5)
  if s < 60 then
    return s .. "s"
  end
  local m = math.floor(s / 60)
  if m < 60 then
    return ("%dm %02ds"):format(m, s % 60)
  end
  return ("%dh %02dm"):format(math.floor(m / 60), m % 60)
end

--- Added/removed line counts of a tool's display diff as colored chunks
--- (DiffAdd for additions, DiffDelete for removals), or nil when the diff
--- added and removed nothing.
local function diff_chunks(p, tool_start)
  local r = tool_region(p, tool_start)
  if not r then
    return nil
  end
  local plus, minus = r.diff_plus or 0, r.diff_minus or 0
  if plus == 0 and minus == 0 then
    return nil
  end
  local out = {}
  if plus > 0 then
    out[#out + 1] = { "+" .. plus, "DiffAdd" }
  end
  if plus > 0 and minus > 0 then
    out[#out + 1] = { "/", "Comment" }
  end
  if minus > 0 then
    out[#out + 1] = { "-" .. minus, "DiffDelete" }
  end
  return out
end

-- Evaluated by Vim for every visible closed fold on every screen draw. The
-- leading status badge lives in the sign column (harness.ui.badge), so
-- foldtext carries only identity and the live readings: duration, diff size,
-- line count, the latest guard decision time, and a finished answer's turn
-- reading (context fill, model, cost) — the three facts the winbar overwrites
-- on the next turn.
function M.text(start, finish)
  start = start or vim.v.foldstart
  finish = finish or vim.v.foldend
  local buf = vim.api.nvim_get_current_buf()
  local p = parse(buf)
  local first = vim.fn.getline(start)

  local identity
  local dur
  local live
  local diff
  local date
  local preview
  local reading
  -- The line count is a live progress readout: it appears only while the
  -- block is still streaming in (its fold reaches the last line), then the
  -- settled fold drops it. A running tool's fold shares that shape, so it is
  -- also where the live elapsed time lives: read from the backend's progress
  -- frames and drawn in the busy color, replaced by the duration marker once
  -- the tool ends.
  local streaming = finish == vim.api.nvim_buf_line_count(buf)
  local lines = streaming and (" (%d lines)"):format(finish - start + 1) or nil

  if first:match("^%-%-%-%s*$") then
    identity = "▸ options"
  elseif first:match(TOOL_OPEN) then
    -- The name is on the opener line (single-line header) or in the
    -- pretty JSON below (multi-line header).
    local name = first:match('"name":%s*"([^"]+)"')
    for lnum = start + 1, math.min(finish, start + 12) do
      if name then
        break
      end
      name = vim.fn.getline(lnum):match('"name":%s*"([^"]+)"')
    end
    identity = "▸ tool: " .. (name or "?")
    dur = duration_for(p, start)
    diff = diff_chunks(p, start)
    local _, tool_date = badge.guard_candidates(p, start)
    date = tool_date
    if streaming then
      local l = live_state.live[buf]
      if l and l.ms and l.ms >= 2000 then
        live = l.ms
      end
    end
  else
    local region = first:match("^<!%-%-.*yap:(%a+)")
    if region then
      if region == "event" then
        -- A top-level note (send prelude, a finished-turn reading, cleared
        -- output, a stopped turn, a fork record) folds as its own unit: label
        -- it with the text the marker records rather than the generic
        -- "yap: event". The reading marker has no text field, so its fill,
        -- model and cost are composed here the same way the assistant fold
        -- reports them.
        local json = first:match("^<!%-%- yap:event (.-) %-%->%s*$")
        local ok, ev = pcall(vim.json.decode, json)
        if ok and type(ev) == "table" and ev.type == "turn_reading" then
          identity = "▸ reading"
          reading = {}
          if type(ev.context_window) == "number" and ev.context_window > 0
            and type(ev.context_prompt) == "number" and ev.context_prompt > 0 then
            reading.pct = math.min(math.floor(ev.context_prompt / ev.context_window * 100 + 0.5), 100)
          end
          if type(ev.model) == "string" then
            reading.model = ev.model
          end
          if type(ev.cost) == "number" and ev.cost > 0 then
            reading.cost = ("$%.4g"):format(ev.cost)
          end
        elseif ok and type(ev) == "table" and ev.text then
          identity = "▸ " .. view.clip(ev.text, 61)
        else
          identity = "▸ yap: event"
        end
      else
        identity = "▸ yap: " .. region
      end
    else
      local role = first:match(HEAD) or "?"
      preview = ""
      for lnum = start + 1, finish do
        local s = view.collapse(vim.fn.getline(lnum))
        if s ~= "" then
          preview = s
          break
        end
      end
      if #preview > 60 then
        preview = view.clip(preview, 61)
      elseif preview == "" then
        preview = "(empty)"
      end
      identity = ("▸ @%s"):format(role)
      if role == "assistant" then
        -- The reading the turn left at the end of this block. A reply that
        -- predates the marker, or a turn with no window or price, has none.
        reading = badge.reading(p, start, finish)
      end
      if not reading then
        -- Nothing to report between identity and preview: keep them one part,
        -- so a plain fold still returns a single string.
        identity = identity .. " │ " .. preview
        preview = nil
      end
    end
  end

  local out = { { identity, "Folded" } }
  if reading then
    if reading.pct then
      out[#out + 1] = { " · ", "Comment" }
      out[#out + 1] = { reading.pct .. "%", badge.reading_hl(reading.pct) }
    end
    if reading.model then
      out[#out + 1] = { " · " .. reading.model, "Comment" }
    end
    if reading.cost then
      out[#out + 1] = { " · " .. reading.cost, "Comment" }
    end
  end
  if preview then
    out[#out + 1] = { " │ " .. preview, "Folded" }
  end
  if live then
    out[#out + 1] = { " · " .. format_duration(live), "YapBusyText" }
  elseif dur then
    out[#out + 1] = { " · " .. format_duration(dur), "Comment" }
  end
  if diff then
    out[#out + 1] = { " · ", "Comment" }
    for _, c in ipairs(diff) do
      out[#out + 1] = c
    end
  end
  if lines then
    out[#out + 1] = { lines, "Comment" }
  end
  if date then
    out[#out + 1] = { "  " .. date:gsub("T", " ") .. " UTC", "Comment" }
  end
  if #out == 1 then
    return out[1][1]
  end
  return out
end

--- Drop a buffer's per-buffer state (BufWipeout). The tick checks already
--- invalidate on buffer-number reuse.
function M.clear_text(buf)
  structure.clear(buf)
  sessions[buf] = nil
end

-- ─── Message navigation ────────────────────────────────────────────────────

--- Bring `lnum` to the first usable row (scrolloff aware), scrolling only
--- downwards: a jump that already landed near the top is left alone. `:normal
--- zt` would do exactly this, but the region jumps double as x/o motions, where
--- running a :normal aborts the pending operator; walking topline up over
--- closed folds touches no operator state.
local function pin_top(lnum)
  local win = vim.api.nvim_get_current_win()
  local scrolloff = vim.api.nvim_get_option_value("scrolloff", { win = win })
  local rows = screen_row(win, lnum) - 1 - scrolloff
  local line = lnum
  while rows > 0 and line > 1 do
    local prev = line - 1
    local closed = vim.fn.foldclosed(prev)
    line = closed == -1 and prev or closed
    rows = rows - 1
  end
  if line < lnum then
    vim.fn.winrestview({ topline = line })
  end
end

-- Message navigation uses the structural heading list (the same parse
-- folding projects), not vim.fn.search: a `# @user` line inside a fenced
-- tool result is literal content, not a message boundary, and a raw regex
-- search cannot see the fence.
local function message_jump(role, backwards)
  local buf = vim.api.nvim_get_current_buf()
  local cur = vim.api.nvim_win_get_cursor(0)[1]
  local target
  local headings = parse(buf).headings
  if backwards then
    for i = #headings, 1, -1 do
      local h = headings[i]
      if h.line < cur and (not role or h.role == role) then
        target = h.line
        break
      end
    end
  else
    for _, h in ipairs(headings) do
      if h.line > cur and (not role or h.role == role) then
        target = h.line
        break
      end
    end
  end
  if target then
    vim.api.nvim_win_set_cursor(0, { target, 0 })
    pin_top(target)
    return target
  end
  return 0
end

function M.next_message()
  return message_jump(nil, false)
end

function M.prev_message()
  return message_jump(nil, true)
end

function M.next_user_message()
  return message_jump("user", false)
end

function M.prev_user_message()
  return message_jump("user", true)
end

function M.next_assistant_message()
  return message_jump("assistant", false)
end

function M.prev_assistant_message()
  return message_jump("assistant", true)
end

-- Region navigation: the three display regions worth hopping between
-- when reviewing a long reply. Like message navigation, this uses the
-- fence- and comment-aware parse folding projects, not vim.fn.search: a
-- `<!-- yap:tool` line inside a fenced result, or inside a thinking region's
-- content (a model reasoning about a tool call quotes the marker verbatim),
-- is literal text, not a boundary, and a raw line search lands on it.
-- These also serve as x/o motions (v]t, d]c), so they move the cursor
-- directly; Neovim records the operator/visual range from that movement.
local function jump_region(kinds, backwards)
  local buf = vim.api.nvim_get_current_buf()
  local cur = vim.api.nvim_win_get_cursor(0)[1]
  local target
  local regions = parse(buf).regions
  if backwards then
    for i = #regions, 1, -1 do
      local d = regions[i]
      if kinds[d.kind] and d.start < cur then
        target = d.start
        break
      end
    end
  else
    for _, d in ipairs(regions) do
      if kinds[d.kind] and d.start > cur then
        target = d.start
        break
      end
    end
  end
  if target then
    vim.api.nvim_win_set_cursor(0, { target, 0 })
    pin_top(target)
    return target
  end
  return 0
end

-- `]t`/`[t` hop between tool calls and thinking: both are machine regions
-- worth reviewing, and a tool call is usually preceded by thinking. `]c`
-- remains thinking-only.
local TOOL_OR_THINK = { tool = true, thinking = true }
local THINK_ONLY = { thinking = true }
local ERROR_ONLY = { error = true }

function M.next_tool()
  return jump_region(TOOL_OR_THINK, false)
end

function M.prev_tool()
  return jump_region(TOOL_OR_THINK, true)
end

function M.next_think()
  return jump_region(THINK_ONLY, false)
end

function M.prev_think()
  return jump_region(THINK_ONLY, true)
end

function M.next_error()
  return jump_region(ERROR_ONLY, false)
end

function M.prev_error()
  return jump_region(ERROR_ONLY, true)
end

-- ─── Buffer setup ──────────────────────────────────────────────────────────

function M.setup_buffer(buf, keys)
  keys = keys or require("harness").config.keymaps
  -- Fold state must exist before the buffer is shown: a hidden session
  -- (:YapEval, a subagent) is created while another buffer is current, so
  -- set_view_level's current-window path cannot install its folds. Initializing
  -- the state here lets the BufWinEnter handler project the default view the
  -- first time the buffer appears in a window.
  local s = state(buf)
  s.default_view = 2 -- default: conversation open, tools & thinking folded
  if vim.api.nvim_get_current_buf() == buf then
    M.set_view_level(2)
  end

  local map = function(lhs, rhs, desc)
    if lhs == "" then
      return
    end
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, desc = "yap: " .. desc })
  end
  -- Also as motions: visual (`v]t` selects to the next tool) and
  -- operator-pending (`d]c` deletes to the next thinking region).
  local map_motion = function(lhs, rhs, desc)
    if lhs == "" then
      return
    end
    vim.keymap.set({ "x", "o" }, lhs, rhs, { buffer = buf, silent = true, desc = "yap: " .. desc })
  end
  map(keys.next_message, M.next_message, "Next message")
  map(keys.prev_message, M.prev_message, "Previous message")
  map(keys.next_user, M.next_user_message, "Next user message")
  map(keys.prev_user, M.prev_user_message, "Previous user message")
  map(keys.next_assistant, M.next_assistant_message, "Next assistant message")
  map(keys.prev_assistant, M.prev_assistant_message, "Previous assistant message")
  -- Block navigation (tools, thinking, errors) opens the fold it lands
  -- on — the neogit "OpenOrScroll" feel — pinning it so it stays open.
  -- The bare functions stay pure jumps so they still work as x/o motions
  -- (v]t, d]c).
  local region_jump = function(fn)
    return function()
      if fn() ~= 0 then
        M.open(vim.api.nvim_win_get_cursor(0)[1], "header")
      end
    end
  end
  map(keys.next_tool, region_jump(M.next_tool), "Next tool call or thinking region")
  map(keys.prev_tool, region_jump(M.prev_tool), "Previous tool call or thinking region")
  map(keys.next_think, region_jump(M.next_think), "Next thinking region")
  map(keys.prev_think, region_jump(M.prev_think), "Previous thinking region")
  map(keys.next_error, region_jump(M.next_error), "Next error region")
  map(keys.prev_error, region_jump(M.prev_error), "Previous error region")
  map_motion(keys.next_tool, M.next_tool, "Select to next tool call or thinking region")
  map_motion(keys.prev_tool, M.prev_tool, "Select to previous tool call or thinking region")
  map_motion(keys.next_think, M.next_think, "Select to next thinking region")
  map_motion(keys.prev_think, M.prev_think, "Select to previous thinking region")
  map_motion(keys.next_error, M.next_error, "Select to next error region")
  map_motion(keys.prev_error, M.prev_error, "Select to previous error region")
  local bind_view = function(key, level, desc)
    map(key, function()
      M.set_view_level(level)
    end, desc)
  end
  bind_view(keys.view_1, 1, "Fold all agent messages (user prompts stay open)")
  bind_view(keys.view_2, 2, "Fold all tool calls and thinking regions")
  bind_view(keys.view_3, 3, "Unfold everything")
  map(keys.toggle_fold, function()
    M.toggle(vim.api.nvim_win_get_cursor(0)[1])
  end, "Toggle fold")
  -- A click on a closed fold opens it; clicks on open content keep native
  -- mouse behavior (cursor placement and drag-select).
  vim.keymap.set("n", "<LeftMouse>", M.mouse_left, {
    buffer = buf,
    expr = true,
    silent = true,
    desc = "yap: open fold on click",
  })
  -- Native user commands update the same state as Tab, including closes.
  -- normal! and Ex commands are also observed before stream edits/leaving.
  for _, command in ipairs({ "za", "zo", "zc", "zA", "zO", "zC", "zR", "zM", "zr", "zm" }) do
    map(command, function()
      -- zo/zc/za raise E490 "No fold found" when the cursor is not on a
      -- fold (or is already in the target state); silent! keeps that a
      -- no-op instead of an E5108 Lua stack trace.
      vim.cmd("silent! normal! " .. (vim.v.count > 0 and tostring(vim.v.count) or "") .. command)
      M.before_change(buf)
    end, command)
  end
end

M.parse = parse

return M
