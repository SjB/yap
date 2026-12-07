-- The guard board (Yap Guard): one read-only projection of this Neovim
-- process's guard activity, laid out as a two-zone inbox-and-log. Parked
-- approvals (live, answered in place) form the inbox: always visible, never
-- folded, each carrying its session as a compact [id] chip. The settled
-- decision history (granted/denied/timed-out) recorded since Neovim started
-- lives below in one collapsible appendix — the board's only fold. History is
-- in-memory (empty on startup; never read back from the audit log), so it only
-- shows what happened while this Neovim was open. `c` clears it; `a` toggles
-- per-session auto-accept for the session under the cursor, `A` toggles it for
-- every session. The board opens as the same bottom drawer as the live tool
-- tail; actions are direct keys on the cursor row.
--
-- The cwd and the live counts are window chrome, not rows: they ride a
-- window-local 'winbar', and the shortcut line is the window's 'statusline',
-- so neither scrolls away however many rows the board holds.

local M = {}

local state = require("harness.state")
local paths = require("harness.path")
local util = require("harness.util")
local view = require("harness.ui.view")
local drawer = require("harness.ui.drawer")
local bar = require("harness.ui.bar")

local function harness()
  return require("harness")
end

local BOARD_NAME = "Yap Guard"
local MAX_HISTORY_ROWS = 30 -- cap the settled-history list

-- Highlight groups: structure is colored, content stays default. Linked
-- (not fixed colors) so every colorscheme renders them.
local HL = {
  approval = "YapGuardApproval",
  granted = "YapGuardGranted",
  denied = "YapGuardDenied",
  meta = "YapGuardMeta",
  hint = "YapGuardHint",
  key = "YapGuardKey",
  command = "YapGuardCommand",
  prompt = "YapGuardPrompt",
  section = "YapGuardSection",
}
view.link(HL.approval, "DiagnosticWarn")
view.link(HL.granted, "DiagnosticOk")
view.link(HL.denied, "DiagnosticError")
view.link(HL.meta, "Comment")
view.link(HL.hint, "Comment")
-- The mnemonic keycap letters are cursive like the words but carry a fixed
-- synthetic accent so they still pop. No semantic link (Keyword, Special,
-- ...) is safe: a monochrome colorscheme resolves them all to the same gray,
-- and a `Comment = { italic = true }` override can drop Comment's foreground
-- entirely. The hue is fixed, never derived from the theme, mirroring the
-- busy spinner's synthetic color so an achromatic theme cannot wash it out.
vim.api.nvim_set_hl(0, HL.key, { fg = "#ffb454", bold = true, italic = true, default = true })
view.link(HL.command, "Title")
view.link(HL.prompt, "Comment")
view.link(HL.section, "Title")

-- The shortcut line, as alternating key/verb segments so each mnemonic letter
-- stands out from the muted verb text. It lives in the window's statusline so
-- it cannot scroll out of view; when the window-local statusline is not drawn
-- (see render) it falls back to the last buffer line.
local function hint_key(s)
  return { text = s, hl = HL.key }
end
local function hint_rest(s)
  return { text = s, hl = HL.hint }
end

local HINT_SEGS = {
  hint_key("a"),
  hint_rest("ccept session"),
  hint_rest(" · "),
  hint_rest("accept "),
  hint_key("A"),
  hint_rest("ll"),
  hint_rest(" · "),
  hint_key("r"),
  hint_rest("un"),
  hint_rest(" · "),
  hint_key("d"),
  hint_rest("eny"),
  hint_rest(" · "),
  hint_key("i"),
  hint_rest("nspect"),
  hint_rest(" · "),
  hint_rest("cop"),
  hint_key("Y"),
  hint_rest(" · "),
  hint_key("c"),
  hint_rest("lear"),
  hint_rest(" · "),
  hint_key("q"),
  hint_rest(" close"),
}

--- The shortcut line rendered for the window-local 'statusline'.
local function hint_statusline()
  local parts = {}
  for _, seg in ipairs(HINT_SEGS) do
    parts[#parts + 1] = bar.segment(seg.text, seg.hl)
  end
  return " " .. table.concat(parts) .. " "
end

-- Highlight groups for the window-local 'winbar' strip that carries the cwd
-- and the live counts above the rows.
local BAR = {
  title = "YapGuardBarTitle",
  sep = "YapGuardBarSep",
  cwd = "YapGuardBarCwd",
  parked = "YapGuardBarParked",
  meta = "YapGuardBarMeta",
}
view.link(BAR.title, "Title")
view.link(BAR.sep, "Comment")
view.link(BAR.cwd, "Directory")
view.link(BAR.parked, "DiagnosticWarn")
view.link(BAR.meta, "Comment")

local ns = vim.api.nvim_create_namespace("yap.guard.hl")

-- The one global board buffer, created lazily.
local board_buf
local cursor_hook_installed = false

-- Ids of parked approvals at the last render, to tell a newly arrived
-- approval (which re-takes focus) from a resolution or history refresh (which
-- must not yank the cursor away from what the user is reading).
local parked_snapshot = {}

-- 1-based summary lines of parked approval rows, in buffer order; `]a`/`[a`
-- jump between them. Rebuilt each render.
local approval_lines = {}

-- Whether the history appendix is expanded. nil means "use the default"
-- (expanded when it is the board's only content, collapsed when there are
-- parked approvals). Preserved across re-renders; updated by za/Tab and by
-- the cursor-moved hook (which catches a mouse click open).
local history_open

-- 1-based buffer line of the history fold header (nil when there is no
-- history). Kept current so the fold toggle can read the fold state back.
local history_header_ln

local function parked_ids()
  local ids = {}
  for buf, ev in pairs(state.pending_approvals) do
    if vim.api.nvim_buf_is_valid(buf) and ev.id then
      ids[ev.id] = true
    end
  end
  return ids
end

local function ensure_board()
  if board_buf and vim.api.nvim_buf_is_valid(board_buf) then
    return board_buf
  end
  board_buf = util.find_or_create_buffer(BOARD_NAME, false, true)
  vim.bo[board_buf].bufhidden = "hide"
  vim.bo[board_buf].modifiable = false
  vim.bo[board_buf].filetype = "" -- plain text; rows carry their own highlights
  return board_buf
end

--- The board buffer, or nil before it is created (used to detect whether the
--- board is on screen without forcing it into existence).
function M.buf()
  if board_buf and vim.api.nvim_buf_is_valid(board_buf) then
    return board_buf
  end
  return nil
end

--- The row under a board buffer line, or nil. `row_map` is a sparse map keyed
--- by line number; storing it in `vim.b` makes Neovim convert it to a list
--- with `vim.NIL` filling the gaps (header/blank lines), so reads must treat
--- `vim.NIL` as "no row here".
local function row_at(buf, line)
  local rows = vim.b[buf].yap_guard_rows
  local row = type(rows) == "table" and rows[line] or nil
  if row == vim.NIL then
    return nil
  end
  return row
end

--- Decode a tool-call argument JSON into the primary target, raw (newlines
--- and heredocs preserved) so the detail can break it at operators.
local function decode_raw(args)
  if not args or args == "" then
    return ""
  end
  local ok, a = pcall(vim.json.decode, args)
  if ok and type(a) == "table" then
    return a.command or a.path or a.url or a.file or vim.inspect(a)
  end
  return tostring(args)
end

--- Parse an ISO timestamp into os.time, or nil when unparseable.
local function ts_time(ts)
  local y, mo, d, h, mi, s = ts:match("(%d+)%-(%d+)%-(%d+)T(%d+):(%d+):(%d+)")
  if not y then
    return nil
  end
  return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s })
end

--- Human "how long ago" from an ISO timestamp; empty when unparseable.
local function age(ts)
  if not ts or ts == "" then
    return ""
  end
  local then_t = ts_time(ts)
  if not then_t then
    return ""
  end
  local diff = os.difftime(os.time(), then_t)
  if diff < 0 then
    diff = 0
  end
  return util.since(diff)
end

-- ─── Rows ──────────────────────────────────────────────────────────────────

local function approval_row(buf, ev)
  return {
    kind = "approval",
    key = "approval:" .. (ev.id or ""),
    buf = buf,
    path = paths.session_path(buf) or vim.api.nvim_buf_get_name(buf),
    session = harness().session_label(buf),
    ev = ev,
    call = state.last_tool_call[buf], -- the gated tool call, for Inspect
    tool = ev.tool or "tool",
    raw_command = decode_raw(ev.command),
    reason = ev.reason or "",
    ts = ev.ts or "",
  }
end

--- Record a resolved approval in this Neovim process's board history. The
--- board never reads the audit log back: it accumulates granted/denied/
--- timed-out decisions from the moment Neovim starts, so it is empty on
--- startup and reflects only what happened while this Neovim was open. `req`
--- is the matching approval_request (its tool/command/reason explain what was
--- gated); it may be nil for a timeout with no parked request, so fields fall
--- back. `approved` is true/false, or nil for a timeout.
function M.record_result(buf, req, approved)
  req = req or {}
  local kind = approved == nil and "timeout" or (approved and "granted" or "denied")
  local ts = os.date("%Y-%m-%dT%H:%M:%S")
  table.insert(state.settled_approvals, {
    kind = kind,
    key = "resolved:" .. (req.id or "") .. ":" .. ts,
    path = paths.session_path(buf) or vim.api.nvim_buf_get_name(buf),
    call = state.last_tool_call[buf], -- { id, occurrence } of the gated tool call (or nil)
    session = harness().session_label(buf),
    tool = req.tool or "tool",
    raw_command = decode_raw(req.command),
    reason = req.reason or "",
    ts = ts,
  })
end

local function newest_first(a, b)
  return (a.ts or "") > (b.ts or "")
end

--- Cap a list to the newest `n` rows (rows are already sorted newest first).
local function cap(rows, n)
  if #rows <= n then
    return rows
  end
  local out = {}
  for i = 1, n do
    out[i] = rows[i]
  end
  return out
end

--- Normalize a session path so parked approvals and settled history group
--- under one section even when they spell the path slightly differently.
local function norm(path)
  return vim.fs.normalize(path or "")
end

--- Live session buffer for each session path, so a history group built from
--- settled rows alone still finds the open buffer behind it (for `a` and `i`).
local function live_buf_by_path()
  local m = {}
  for buf in pairs(state.sessions) do
    if vim.api.nvim_buf_is_valid(buf) then
      local p = paths.session_path(buf) or vim.api.nvim_buf_get_name(buf)
      if p ~= "" then
        m[norm(p)] = buf
      end
    end
  end
  return m
end

--- Build the board as two zones: parked approvals (the inbox, newest first,
--- always visible) and the settled history grouped by session (the appendix).
--- History is capped globally (30 rows) so one busy session never starves the
--- rest of the board.
local function build_rows()
  local pending = {}
  for buf, ev in pairs(state.pending_approvals) do
    if vim.api.nvim_buf_is_valid(buf) then
      pending[#pending + 1] = approval_row(buf, ev)
    end
  end
  table.sort(pending, newest_first)

  local history = {}
  for i = #state.settled_approvals, 1, -1 do
    history[#history + 1] = state.settled_approvals[i]
  end
  history = cap(history, MAX_HISTORY_ROWS)

  -- Group settled rows by session path, preserving newest-first order; a
  -- group's rows are already newest-first because history was built so.
  local live = live_buf_by_path()
  local groups = {}
  local by_path = {}
  for _, rec in ipairs(history) do
    local p = norm(rec.path)
    local g = by_path[p]
    if not g then
      g = { path = p, session = rec.session or "", buf = live[p], rows = {} }
      by_path[p] = g
      groups[#groups + 1] = g
    end
    local row = {}
    for k, v in pairs(rec) do
      row[k] = v
    end
    row.buf = g.buf
    g.rows[#g.rows + 1] = row
  end
  table.sort(groups, function(a, b)
    return (a.rows[1].ts or "") > (b.rows[1].ts or "")
  end)

  return pending, groups
end

-- ─── Rendering ─────────────────────────────────────────────────────────────

--- The glyph and its highlight for an approval/settled row.
local function row_glyph(row)
  if row.kind == "approval" then
    return harness().config.icons.approval, HL.approval
  elseif row.kind == "granted" then
    return harness().config.icons.done, HL.granted
  elseif row.kind == "denied" or row.kind == "timeout" then
    return "✗", HL.denied
  end
  return nil, nil
end

--- The session's short id as a `[07-001]` chip, or nil when there is none.
local function session_chip(row)
  local name = row.path and paths.session_name(row.path)
  if not name or name == "" or name == "." or name == "/" then
    return nil
  end
  return "[" .. name .. "]"
end

local function pending_summary(row)
  local glyph, glyph_hl = row_glyph(row)
  local reason = view.clip(row.reason, 56)
  if reason == "" then
    reason = row.kind
  end
  local when = age(row.ts)
  local segs = {
    { text = "  " },
    { text = glyph, hl = glyph_hl },
    { text = "  " },
    { text = reason, hl = glyph_hl },
  }
  local chip = session_chip(row)
  if chip then
    segs[#segs + 1] = { text = "  " .. chip, hl = HL.meta }
  end
  if when ~= "" then
    segs[#segs + 1] = { text = " · " .. when, hl = HL.meta }
  end
  return segs
end

--- Detail lines for a parked row: the payload rendered like the live tail's
--- `$ command` header — a muted prompt (`$ ` for bash, the tool name
--- otherwise) and the bright payload, wrapped at shell operators.
local function detail_lines(row)
  local tool = row.tool or "?"
  local payload = row.raw_command or ""
  local prompt = tool == "bash" and "$ " or (tool .. " ")
  if payload == "" then
    return { { { text = "    " }, { text = tool, hl = HL.prompt } } }
  end
  -- Continuations indent by the prompt width so they align under the command
  -- text (under `$ ` for bash), mirroring the live tail.
  local lines = view.shell_lines(payload, (" "):rep(#prompt))
  local out = {
    { { text = "    " }, { text = prompt, hl = HL.prompt }, { text = lines[1], hl = HL.command } },
  }
  for i = 2, #lines do
    out[#out + 1] = { { text = "    " }, { text = lines[i], hl = HL.command } }
  end
  return out
end

--- A one-line command preview for a settled row, so the history answers
--- "what ran?" without a second line: `$ <cmd>` for bash, the tool name and
--- payload otherwise.
local function command_preview(row)
  local tool = row.tool or "?"
  local payload = row.raw_command or ""
  if payload == "" then
    return tool
  end
  local first = payload:match("^[^\r\n]*") or ""
  first = view.clip(first:gsub("%s+$", ""), 42)
  if tool == "bash" then
    return "$ " .. first
  end
  return tool .. " " .. first
end

local function history_summary(row)
  local glyph, glyph_hl = row_glyph(row)
  local reason = view.clip(row.reason, 40)
  if reason == "" then
    reason = row.kind
  end
  local when = age(row.ts)
  local segs = {
    { text = "    " },
    { text = glyph, hl = glyph_hl },
    { text = "  " },
    { text = reason, hl = glyph_hl },
    { text = "  ·  " .. command_preview(row), hl = HL.command },
  }
  if when ~= "" then
    segs[#segs + 1] = { text = "  " .. when, hl = HL.meta }
  end
  return segs
end

local function session_title(g)
  local label = view.clip(g.session ~= "" and g.session or g.path, 60)
  return {
    { text = "  " },
    { text = label, hl = HL.section },
  }
end

-- Fold-state chevrons. The header line bakes in the open glyph; the foldtext
-- swaps it for the closed glyph, so the chevron reflects the appendix's
-- open/closed state without per-window buffer edits (folds are window-local).
local CHEV_OPEN = "▾"
local CHEV_CLOSED = "▸"

local function history_header(count)
  return {
    { text = " " },
    { text = CHEV_OPEN, hl = HL.section },
    { text = (" History (%d)"):format(count), hl = HL.section },
  }
end

--- Rebuild the board buffer: parked approvals first (the inbox), then the
--- history appendix as the board's only fold. The cwd and the counts are not
--- buffer lines: they live in the window's 'winbar' (see M.winbar), so they
--- stay on screen however far the rows scroll.
local function render()
  local buf = ensure_board()
  local pending, groups = build_rows()

  local lines = {}
  local highlights = {}
  local row_map = {}
  local key_lines = {}
  local first_row_line
  approval_lines = {}

  local function add(text, hl)
    lines[#lines + 1] = text
    if hl then
      highlights[#highlights + 1] = { #lines - 1, hl, 0, #text }
    end
  end

  local function emit_segments(segs)
    local line = #lines -- 0-based index of the line about to be appended
    local text = {}
    local col = 0
    for _, seg in ipairs(segs) do
      text[#text + 1] = seg.text
      if seg.hl then
        highlights[#highlights + 1] = { line, seg.hl, col, col + #seg.text }
      end
      col = col + #seg.text
    end
    lines[#lines + 1] = table.concat(text)
  end

  -- Emit a summary line plus its detail lines; every line maps back to `row`
  -- so row actions work on the detail lines too. Returns the 1-based summary
  -- line.
  local function emit_row(row, summary, detail)
    local start = #lines + 1
    if not first_row_line then
      first_row_line = start
    end
    emit_segments(summary)
    row_map[start] = row
    key_lines[row.key] = start
    for _, segs in ipairs(detail) do
      emit_segments(segs)
      row_map[#lines] = row
    end
    return start
  end

  local focus_line

  -- Inbox: parked approvals, newest first, always fully visible. A blank
  -- line (no rule) separates consecutive approvals.
  for idx, row in ipairs(pending) do
    if idx > 1 then
      add("")
    end
    local start = emit_row(row, pending_summary(row), detail_lines(row))
    approval_lines[#approval_lines + 1] = start
    if not focus_line then
      focus_line = start
    end
  end

  -- Appendix: the settled history, one fold, grouped under session titles.
  local history_header_line, history_last_line
  if #groups > 0 then
    add("")
    local count = 0
    for _, g in ipairs(groups) do
      count = count + #g.rows
    end
    local hrow = { kind = "history_header", key = "history" }
    history_header_line = emit_row(hrow, history_header(count), {})
    for _, g in ipairs(groups) do
      local srow = { kind = "section", key = "section:" .. g.path, path = g.path, buf = g.buf, session = g.session }
      emit_row(srow, session_title(g), {})
      for _, row in ipairs(g.rows) do
        emit_row(row, history_summary(row), {})
      end
    end
    history_last_line = #lines
  end

  -- 'laststatus' 0 draws no statusline and 3 draws one for the whole editor,
  -- so a window-local one is not shown: keep the shortcuts in the buffer then
  -- rather than losing them.
  if vim.o.laststatus == 0 or vim.o.laststatus == 3 then
    add("")
    emit_segments(HINT_SEGS)
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(highlights) do
    vim.api.nvim_buf_add_highlight(buf, ns, h[2], h[1], h[3], h[4])
  end
  vim.bo[buf].modifiable = false

  vim.b[buf].yap_guard_rows = row_map

  -- The newest parked approval is the board's focus; pending sorts newest
  -- first, so the first `approval` row is the newest parked approval whenever
  -- one exists.
  return {
    history_header_line = history_header_line,
    history_last_line = history_last_line,
    first_row_line = first_row_line,
    key_lines = key_lines,
    focus_line = focus_line,
    pending_count = #pending,
  }
end

--- Live counts for the winbar. The winbar expression runs on every redraw, so
--- this must stay cheap: no sorting, no row building.
local function live_counts()
  local parked = 0
  for buf in pairs(state.pending_approvals) do
    if vim.api.nvim_buf_is_valid(buf) then
      parked = parked + 1
    end
  end
  local auto = 0
  for buf in pairs(state.auto_accept) do
    if state.auto_accept[buf] and vim.api.nvim_buf_is_valid(buf) then
      auto = auto + 1
    end
  end
  return parked, math.min(#state.settled_approvals, MAX_HISTORY_ROWS), auto
end

--- The board's window-local 'winbar': the full cwd on the left, the live
--- counts on the right. It is set as a `%!` expression (see M.toggle), so
--- Neovim re-evaluates it on redraw rather than the board re-rendering text.
--- Returns "" whenever the window is showing something other than the board,
--- so a panel reused by :e never wears the guard bar.
function M.winbar()
  local win, buf = bar.target(board_buf)
  local board = M.buf()
  if not board or buf ~= board then
    return ""
  end

  local cwd = vim.fs.normalize(vim.fn.getcwd())
  local left_text = " Yap Guard · " .. cwd
  local left = bar.segment(" Yap Guard ", BAR.title) .. bar.segment("· ", BAR.sep) .. bar.segment(cwd, BAR.cwd)

  local parked, history, auto = live_counts()
  local right, right_text = {}, {}
  if parked > 0 then
    right[#right + 1] = bar.segment(("Parked %d"):format(parked), BAR.parked)
    right_text[#right_text + 1] = ("Parked %d"):format(parked)
  end
  if history > 0 then
    right[#right + 1] = bar.segment(("History %d"):format(history), BAR.meta)
    right_text[#right_text + 1] = ("History %d"):format(history)
  end
  local auto_text = state.auto_accept_global and "auto all" or (auto > 0 and ("auto %d"):format(auto))
  if auto_text then
    auto_text = harness().config.icons.auto_accept .. " " .. auto_text
    right[#right + 1] = bar.segment(auto_text, BAR.parked)
    right_text[#right_text + 1] = auto_text
  end

  -- The cwd wins the space: drop the counts when the two would not fit.
  local width = win and vim.api.nvim_win_get_width(win) or vim.o.columns
  local sep = bar.segment(" · ", BAR.sep)
  local right_w = #right_text > 0 and vim.fn.strdisplaywidth(table.concat(right_text, " · ")) + #right_text - 1 or 0
  if right_w == 0 or vim.fn.strdisplaywidth(left_text) + right_w + 2 > width then
    return left
  end
  return left .. "%=" .. table.concat(right, sep) .. " "
end

local function default_history_open(pending_count)
  if history_open ~= nil then
    return history_open
  end
  return pending_count == 0
end

--- Apply the board's single fold (the history appendix). The fold state is
--- read from `history_open` (kept in sync by za/Tab and the cursor-moved
--- hook), falling back to "expanded when it is the only content".
local function apply_folds(buf, result)
  local open = default_history_open(result.pending_count or 0)
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_call(win, function()
        vim.api.nvim_set_option_value("foldmethod", "manual", { win = win, scope = "local" })
        vim.api.nvim_set_option_value("foldminlines", 0, { win = win, scope = "local" })
        vim.api.nvim_set_option_value(
          "foldtext",
          "v:lua.require'harness.ui.guard'.foldtext()",
          { win = win, scope = "local" }
        )
        vim.cmd("normal! zE")
        if result.history_header_line then
          vim.cmd(("%d,%dfold"):format(result.history_header_line, result.history_last_line))
          if open then
            vim.cmd(("%dfoldopen"):format(result.history_header_line))
          else
            vim.cmd(("%dfoldclose"):format(result.history_header_line))
          end
        end
      end)
    end
  end
  history_header_ln = result.history_header_line
end

function M.foldtext()
  -- The header bakes in the open chevron; swap it for the closed glyph in the
  -- folded summary so the chevron reflects the appendix's fold state.
  return vim.fn.getline(vim.v.foldstart):gsub(CHEV_OPEN, CHEV_CLOSED, 1)
end

-- ─── Row actions ───────────────────────────────────────────────────────────

local function approve_row(row)
  if row.kind == "approval" then
    harness().answer_approval(row.buf, true)
  end
end

local function deny_row(row)
  if row.kind == "approval" then
    harness().answer_approval(row.buf, false)
  end
end

local function inspect_row(row)
  if row.path then
    harness().reveal_call(row.path, row.call)
  end
end

local function copy_bash_command(row)
  if row.tool ~= "bash" or row.raw_command == "" then
    return
  end
  -- Avoid clipboard=unnamedplus aliasing the unnamed write over the + register.
  local clipboard = vim.opt.clipboard:get()
  vim.opt.clipboard:remove("unnamedplus")
  vim.fn.setreg('"', row.raw_command)
  vim.opt.clipboard = clipboard
  vim.fn.setreg("+", row.raw_command)
end

--- Toggle per-session auto-accept for the session of the row under the cursor.
--- A row whose session buffer has closed has no live buffer to toggle: a no-op.
local function toggle_session_auto(row)
  if not row or not row.buf or not vim.api.nvim_buf_is_valid(row.buf) then
    return
  end
  M.toggle_auto_accept(row.buf)
end

-- ─── Board lifecycle ───────────────────────────────────────────────────────

local function install_keymaps(buf)
  local cfg = harness().config
  vim.keymap.set("n", "q", function()
    M.toggle()
  end, { buffer = buf, silent = true, desc = "yap: close guard board" })
  if cfg.keymaps.live ~= "" then
    vim.keymap.set("n", cfg.keymaps.live, function()
      harness().live()
    end, { buffer = buf, silent = true, desc = "yap: toggle live tool output" })
  end
  if cfg.keymaps.guard ~= "" then
    vim.keymap.set("n", cfg.keymaps.guard, function()
      M.toggle()
    end, { buffer = buf, silent = true, desc = "yap: guard board" })
  end

  -- The only fold is the history appendix. za/<Tab> toggle it when the cursor
  -- is on (or inside, when open) the fold; pending rows are never folded, so
  -- they are a no-op here.
  local function toggle_fold()
    local line = vim.api.nvim_win_get_cursor(0)[1]
    if vim.fn.foldlevel(line) == 0 and vim.fn.foldclosed(line) == -1 then
      return -- not on the appendix
    end
    vim.cmd("silent! normal! za")
    history_open = history_header_ln ~= nil and vim.fn.foldclosed(history_header_ln) == -1
  end
  vim.keymap.set("n", "za", toggle_fold, { buffer = buf, silent = true, desc = "yap: expand/collapse history" })
  vim.keymap.set("n", "<Tab>", toggle_fold, { buffer = buf, silent = true, desc = "yap: expand/collapse history" })
  -- A click on a closed row opens it; open content keeps native mouse
  -- behavior (matches the session buffer).
  vim.keymap.set("n", "<LeftMouse>", require("harness.ui.fold").mouse_left, {
    buffer = buf,
    expr = true,
    silent = true,
    desc = "yap: open guard row on click",
  })

  local function jump_approval(dir)
    if #approval_lines == 0 then
      return
    end
    local cur = vim.api.nvim_win_get_cursor(0)[1]
    local target
    if dir > 0 then
      for _, ln in ipairs(approval_lines) do
        if ln > cur then
          target = ln
          break
        end
      end
      target = target or approval_lines[1]
    else
      for i = #approval_lines, 1, -1 do
        if approval_lines[i] < cur then
          target = approval_lines[i]
          break
        end
      end
      target = target or approval_lines[#approval_lines]
    end
    if target then
      vim.api.nvim_win_set_cursor(0, { target, 0 })
    end
  end
  vim.keymap.set("n", "]a", function()
    jump_approval(1)
  end, { buffer = buf, silent = true, desc = "yap: next parked approval" })
  vim.keymap.set("n", "[a", function()
    jump_approval(-1)
  end, { buffer = buf, silent = true, desc = "yap: previous parked approval" })

  local function act(action)
    return function()
      local row = row_at(buf, vim.api.nvim_win_get_cursor(0)[1])
      if row then
        action(row)
      end
    end
  end
  vim.keymap.set("n", "r", act(approve_row), { buffer = buf, silent = true, desc = "yap: approve guard row" })
  vim.keymap.set("n", "d", act(deny_row), { buffer = buf, silent = true, desc = "yap: deny guard row" })
  vim.keymap.set("n", "i", act(inspect_row), { buffer = buf, silent = true, desc = "yap: inspect guard row" })
  vim.keymap.set("n", "Y", act(copy_bash_command), { buffer = buf, silent = true, desc = "yap: copy bash command" })
  vim.keymap.set(
    "n",
    "a",
    act(toggle_session_auto),
    { buffer = buf, silent = true, desc = "yap: toggle per-session auto-accept" }
  )
  vim.keymap.set("n", "A", function()
    M.toggle_auto_accept_global()
  end, { buffer = buf, silent = true, desc = "yap: toggle global auto-accept" })
  vim.keymap.set("n", "c", function()
    M.clear()
  end, { buffer = buf, silent = true, desc = "yap: clear guard history" })
end

--- Open (or focus) the board, or close it when already open. The board is a
--- global bottom drawer anchored to the session it was toggled from, stacked
--- above that session's live tail when it is open (the canonical session →
--- guard → log order), otherwise directly below the session window. Closing
--- returns the cursor to the window it was toggled from.
function M.toggle()
  local buf = ensure_board()
  local cur = vim.api.nvim_get_current_buf()

  -- Sync `history_open` from the live fold whenever the cursor moves (a mouse
  -- click opens the appendix through the generic fold handler, which does not
  -- know about this flag).
  if not cursor_hook_installed then
    cursor_hook_installed = true
    vim.api.nvim_create_autocmd("CursorMoved", {
      buffer = buf,
      callback = function()
        if history_header_ln then
          local closed = vim.fn.foldclosed(history_header_ln)
          if closed == -1 then
            history_open = true
          elseif closed == history_header_ln then
            history_open = false
          end
        end
      end,
    })
  end

  local owner = harness().session_of(cur)
  vim.b[buf].yap_owner = owner
  local split, anchor
  if owner then
    local tail = harness().tail_buffer(owner)
    local log_win = drawer.win_in_tab(tail, vim.api.nvim_get_current_tabpage())
    if log_win then
      split, anchor = "above", log_win
    else
      split, anchor = "below", drawer.owner_window(owner)
    end
  else
    split, anchor = "below", vim.api.nvim_get_current_win()
  end

  local win = drawer.open_at(buf, drawer.half_screen(anchor), nil, split, anchor)
  if not win then
    return
  end
  -- The cwd and the counts are window chrome, not rows: the winbar keeps them
  -- on screen while the rows scroll, and the statusline keeps the shortcuts
  -- visible at the bottom.
  vim.api.nvim_set_option_value("winbar", "%!v:lua.require'harness.ui.guard'.winbar()", { win = win, scope = "local" })
  vim.api.nvim_set_option_value("statusline", hint_statusline(), { win = win, scope = "local" })
  local result = render()
  install_keymaps(buf)
  apply_folds(buf, result)
  parked_snapshot = parked_ids()
  vim.api.nvim_win_set_cursor(win, { result.focus_line or result.first_row_line or 1, 0 })
end

--- Clear the settled decision history recorded this Neovim process. The
--- audit log is left intact; parked approvals are live state answered via
--- r/d — `c` does not touch them.
function M.clear()
  state.settled_approvals = {}
  M.touch()
end

--- Toggle per-session auto-accept (`a`): while on, this session's incoming
--- approval requests are answered Run immediately, and a currently parked
--- approval for this session is swept as Run too. Session-lifetime only.
function M.toggle_auto_accept(buf)
  state.auto_accept[buf] = not state.auto_accept[buf]
  if state.auto_accept[buf] and state.pending_approvals[buf] then
    harness().answer_approval(buf, true)
  end
  M.touch()
end

--- Toggle global auto-accept (`A`): while on, every session's incoming
--- approval requests are answered Run immediately, and any currently parked
--- approvals across all sessions are swept as Run too. Session-lifetime only.
function M.toggle_auto_accept_global()
  state.auto_accept_global = not state.auto_accept_global
  if state.auto_accept_global then
    local owners = {}
    for owner in pairs(state.pending_approvals) do
      if vim.api.nvim_buf_is_valid(owner) then
        owners[#owners + 1] = owner
      end
    end
    for _, owner in ipairs(owners) do
      harness().answer_approval(owner, true)
    end
  end
  M.touch()
end

--- Re-render the board when an approval event changes the open set, but only
--- while it is on screen (a hidden board re-renders on next open). A newly
--- arrived approval re-focuses the cursor; a resolution or history refresh
--- keeps the cursor on the row the user was on.
function M.touch()
  if not board_buf or not vim.api.nvim_buf_is_valid(board_buf) then
    return
  end
  local wins = vim.fn.win_findbuf(board_buf)
  if #wins == 0 then
    return
  end
  local win = wins[1]
  local cur = vim.api.nvim_win_get_cursor(win)[1]
  local row = row_at(board_buf, cur)
  local key = row and row.key

  local ids = parked_ids()
  local fresh = false
  for id in pairs(ids) do
    if not parked_snapshot[id] then
      fresh = true
      break
    end
  end

  local result = render()
  apply_folds(board_buf, result)
  parked_snapshot = ids

  local line = fresh and result.focus_line or (key and result.key_lines[key]) or result.first_row_line or 1
  vim.api.nvim_win_set_cursor(win, { line, 0 })
  util.redraw_status() -- re-evaluates the winbar and statusline expressions
end

return M
