-- One read-only guard board per session. A parked approval stays visible at
-- the top; each settled decision folds independently beneath it. History is
-- in memory only. `a` toggles auto-accept for that session. Actions are
-- direct keys on the cursor row.
--
-- The description and the live counts are window chrome, not rows: they ride a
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

-- Highlight groups for the window-local 'winbar' strip that carries the description
-- and the live counts above the rows.
local BAR = {
  title = "YapGuardBarTitle",
  sep = "YapGuardBarSep",
  description = "YapGuardBarDescription",
  parked = "YapGuardBarParked",
  meta = "YapGuardBarMeta",
}
view.link(BAR.title, "Title")
view.link(BAR.sep, "Comment")
view.link(BAR.description, "Directory")
view.link(BAR.parked, "DiagnosticWarn")
view.link(BAR.meta, "Comment")

local ns = vim.api.nvim_create_namespace("yap.guard.hl")

local boards = {} -- owner -> board projection
local next_result = 0

--- The session whose board shows `buf`'s guard state. A subagent has no board
--- of its own: it shares its parent's, so every child event re-renders the
--- parent's board and the parent's auto-accept covers it.
local function board_owner(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return buf
  end
  local parent = vim.b[buf].yap_subagent_parent
  if parent and vim.api.nvim_buf_is_valid(parent) and vim.b[parent].yap then
    return parent
  end
  return buf
end

--- The session's guard buffer, without creating it. A subagent resolves to its
--- parent's board.
function M.buf(owner)
  owner = board_owner(owner)
  local board = boards[owner]
  return board and vim.api.nvim_buf_is_valid(board.buf) and board.buf or nil
end

local function capture_folds(board, win)
  vim.api.nvim_win_call(win, function()
    if not vim.wo.foldenable then
      return
    end
    for _, fold in ipairs(board.folds) do
      if vim.fn.foldlevel(fold.start) > 0 then
        board.open[fold.key] = vim.fn.foldclosed(fold.start) == -1 or nil
      end
    end
  end)
end

local function ensure_board(owner)
  owner = board_owner(owner)
  if M.buf(owner) then
    return boards[owner]
  end
  local buf = util.find_or_create_buffer(BOARD_NAME .. " #" .. owner, false, true)
  local board = { buf = buf, folds = {}, open = {} }
  boards[owner] = board
  vim.b[buf].yap_owner = owner
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "" -- plain text; rows carry their own highlights
  vim.api.nvim_create_autocmd("BufWinLeave", {
    buffer = buf,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_get_buf(win) == buf then
        capture_folds(board, win)
      end
    end,
  })
  return board
end

function M.forget(owner)
  local board = boards[owner]
  local buf = board and vim.api.nvim_buf_is_valid(board.buf) and board.buf or nil
  boards[owner] = nil
  state.auto_accept[owner] = nil
  if buf then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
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

local function session_path(buf)
  return vim.fs.normalize(paths.session_path(buf) or vim.api.nvim_buf_get_name(buf))
end

local function approval_row(buf, ev)
  return {
    kind = "approval",
    key = "approval:" .. buf .. ":" .. (ev.id or ""),
    buf = buf,
    path = session_path(buf),
    ev = ev,
    call = state.last_tool_call[buf], -- the gated tool call, for Inspect
    tool = ev.tool or "tool",
    raw_command = decode_raw(ev.command),
    reason = ev.reason or "",
    ts = ev.ts or "",
  }
end

--- The session buffers whose parked approvals this board shows: the owner's
--- own first, then its running subagents (sorted by buffer number so the row
--- order stays stable across renders).
local function pending_sessions(owner)
  local out = {}
  if state.pending_approvals[owner] then
    out[#out + 1] = owner
  end
  local children = state.subagent_children[owner]
  if children then
    local list = {}
    for _, child in pairs(children) do
      if vim.api.nvim_buf_is_valid(child) and state.pending_approvals[child] then
        list[#list + 1] = child
      end
    end
    table.sort(list, function(x, y)
      return x < y
    end)
    for _, child in ipairs(list) do
      out[#out + 1] = child
    end
  end
  return out
end

local function pending_rows(owner)
  local rows = {}
  for _, s in ipairs(pending_sessions(owner)) do
    rows[#rows + 1] = approval_row(s, state.pending_approvals[s])
  end
  return rows
end

--- Record a resolved approval in this Neovim process's board history. The
--- board never reads the audit log back: it accumulates granted/denied/
--- timed-out decisions from the moment Neovim starts, so it is empty on
--- startup and reflects only what happened while this Neovim was open. `req`
--- is the matching approval_request (its tool/command/reason explain what was
--- gated); it may be nil for a timeout with no parked request, so fields fall
--- back. `approved` is true/false, or nil for a timeout. `auto` marks an
--- approval the frontend granted without the human answering (auto-accept),
--- which the folded summary labels "Auto-approved" instead of "Approved".
function M.record_result(buf, req, approved, auto)
  req = req or {}
  local kind = approved == nil and "timeout" or (approved and "granted" or "denied")
  local ts = os.date("%Y-%m-%dT%H:%M:%S")
  -- A subagent's decision lands on the parent's board: key the history by the
  -- board's session path, but keep the row's own `path` (and tool call) on
  -- the buffer the call actually ran in, so Inspect opens the right session.
  local history_path = session_path(board_owner(buf))
  local history = state.settled_approvals[history_path] or {}
  state.settled_approvals[history_path] = history
  next_result = next_result + 1
  table.insert(history, 1, {
    kind = kind,
    key = "resolved:" .. next_result,
    path = session_path(buf),
    call = state.last_tool_call[buf], -- { id, occurrence } of the gated tool call (or nil)
    tool = req.tool or "tool",
    raw_command = decode_raw(req.command),
    reason = req.reason or "",
    auto = auto == true,
    ts = ts,
  })
  if #history > MAX_HISTORY_ROWS then
    history[#history] = nil
  end
end

-- ─── Rendering ─────────────────────────────────────────────────────────────

--- The glyph and its highlight for an approval/settled row.
local function row_glyph(row)
  if row.kind == "approval" then
    return harness().config.icons.approval, HL.approval
  elseif row.kind == "granted" then
    if row.auto then
      return harness().config.icons.auto_accept, HL.granted
    end
    return harness().config.icons.done, HL.granted
  elseif row.kind == "denied" or row.kind == "timeout" then
    return "✗", HL.denied
  end
  return nil, nil
end

--- The session's short id as a `[07-001]` chip, or nil when there is none.
local function session_chip_text(path)
  local name = path and paths.session_name(path)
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
    { text = glyph, hl = glyph_hl },
    { text = "  " },
    { text = reason, hl = glyph_hl },
  }
  local chip = session_chip_text(row.path)
  if chip then
    segs[#segs + 1] = { text = "  " .. chip, hl = HL.meta }
  end
  if when ~= "" then
    segs[#segs + 1] = { text = " · " .. when, hl = HL.meta }
  end
  return segs
end

--- Detail lines for a row: the payload rendered like the live tail's
--- `$ command` header — a muted prompt (`$ ` for bash, the tool name
--- otherwise) and the bright payload, wrapped at shell operators.
local function detail_lines(row)
  local indent = "  "
  local tool = row.tool or "?"
  local payload = row.raw_command or ""
  local prompt = tool == "bash" and "$ " or (tool .. " ")
  if payload == "" then
    return { { { text = indent }, { text = tool, hl = HL.prompt } } }
  end
  -- Continuations indent by the prompt width so they align under the command
  -- text (under `$ ` for bash), mirroring the live tail.
  local lines = view.shell_lines(payload, (" "):rep(#prompt))
  local out = {
    { { text = indent }, { text = prompt, hl = HL.prompt }, { text = lines[1], hl = HL.command } },
  }
  for i = 2, #lines do
    out[#out + 1] = { { text = indent }, { text = lines[i], hl = HL.command } }
  end
  return out
end

-- Closed rows show decision metadata instead of reusing the expanded header.
local CHEV_OPEN = "▾"
local CHEV_CLOSED = "▸"
local OUTCOME = { granted = "Approved", denied = "Denied", timeout = "Timed out" }

local function history_summary(row)
  local glyph, glyph_hl = row_glyph(row)
  local reason = view.clip(row.reason, 40)
  if reason == "" then
    reason = row.kind
  end
  local when = age(row.ts)
  local segs = {
    { text = CHEV_OPEN .. " ", hl = HL.section },
    { text = glyph, hl = glyph_hl },
    { text = "  " },
    { text = reason, hl = glyph_hl },
  }
  if when ~= "" then
    segs[#segs + 1] = { text = "  " .. when, hl = HL.meta }
  end
  return segs
end

local function folded_summary(row)
  local glyph = row_glyph(row)
  local outcome = row.kind == "granted" and row.auto and "Auto-approved" or OUTCOME[row.kind]
  local parts = { CHEV_CLOSED .. " " .. glyph .. "  " .. outcome, row.tool }
  local when = age(row.ts)
  if when ~= "" then
    parts[#parts + 1] = when .. " ago"
  end
  local reason = view.collapse(row.reason)
  if reason ~= "" then
    parts[#parts + 1] = reason
  end
  return table.concat(parts, " · ")
end

--- Rebuild the flat approval list. The session description and the counts
--- stay on screen in the winbar, not in the buffer text.
local function render(owner, board)
  local buf = board.buf
  local pending = pending_rows(owner)
  local history = state.settled_approvals[session_path(owner)] or {}
  local lines, highlights, row_map, key_lines = {}, {}, {}, {}
  local folds, open = {}, {}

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
    emit_segments(summary)
    row_map[start] = row
    key_lines[row.key] = start
    for _, segs in ipairs(detail) do
      emit_segments(segs)
      row_map[#lines] = row
    end
    return start
  end

  if #pending > 0 then
    for i, row in ipairs(pending) do
      local start = emit_row(row, pending_summary(row), detail_lines(row))
      if i == 1 then
        board.approval_line = start
      end
    end
  else
    board.approval_line = nil
  end
  if #history > 0 then
    if #pending > 0 then
      lines[#lines + 1] = ""
    end
    emit_segments({ { text = "History", hl = HL.section } })
  end
  for _, row in ipairs(history) do
    local start = emit_row(row, history_summary(row), detail_lines(row))
    folds[#folds + 1] = { start = start, finish = #lines, key = row.key }
    open[row.key] = board.open[row.key]
  end
  board.folds, board.open = folds, open

  if #lines == 0 then
    emit_segments({ { text = "No approvals for this session yet.", hl = HL.meta } })
  end

  -- 'laststatus' 0 draws no statusline and 3 draws one for the whole editor,
  -- so a window-local one is not shown: keep the shortcuts in the buffer then
  -- rather than losing them.
  if vim.o.laststatus == 0 or vim.o.laststatus == 3 then
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    emit_segments(HINT_SEGS)
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(highlights) do
    vim.api.nvim_buf_add_highlight(buf, ns, h[2], h[1], h[3], h[4])
  end
  vim.bo[buf].modifiable = false

  board.rows = row_map

  return key_lines
end

--- Show the owning session's description and counts. A reused drawer window
--- showing ordinary content must not wear the guard bar.
function M.winbar()
  local win, buf = bar.target(vim.api.nvim_get_current_buf())
  local owner = vim.b[buf].yap_owner
  if not owner or M.buf(owner) ~= buf or not vim.api.nvim_buf_is_valid(owner) then
    return ""
  end

  local label = require("harness.session").description(owner)
  if not label or label == "" then
    label = session_chip_text(session_path(owner)) or "Session"
  end
  local left_text = "Yap Guard · " .. label
  local left = bar.segment("Yap Guard ", BAR.title)
    .. bar.segment("· ", BAR.sep)
    .. bar.segment(label, BAR.description)
  local parked_count = #pending_sessions(owner)
  local history = #(state.settled_approvals[session_path(owner)] or {})
  local right, right_text = {}, {}
  if parked_count > 0 then
    local parked_label = ("Parked %d"):format(parked_count)
    right[#right + 1] = bar.segment(parked_label, BAR.parked)
    right_text[#right_text + 1] = parked_label
  end
  if history > 0 then
    right[#right + 1] = bar.segment(("History %d"):format(history), BAR.meta)
    right_text[#right_text + 1] = ("History %d"):format(history)
  end
  if state.auto_accept[owner] then
    local auto_text = harness().config.icons.auto_accept .. " auto"
    right[#right + 1] = bar.segment(auto_text, BAR.parked)
    right_text[#right_text + 1] = auto_text
  end

  -- The description wins the space: drop counts when both would not fit.
  local width = win and vim.api.nvim_win_get_width(win) or vim.o.columns
  local sep = bar.segment(" · ", BAR.sep)
  local right_w = #right_text > 0 and vim.fn.strdisplaywidth(table.concat(right_text, " · ")) + #right_text - 1 or 0
  if right_w == 0 or vim.fn.strdisplaywidth(left_text) + right_w + 2 > width then
    return left
  end
  return left .. "%=" .. table.concat(right, sep) .. " "
end

local function apply_folds(board, win)
  vim.api.nvim_win_call(win, function()
    vim.wo.foldmethod = "manual"
    vim.wo.foldminlines = 0
    vim.wo.foldcolumn = "0"
    vim.wo.foldtext = "v:lua.require'harness.ui.guard'.foldtext()"
    vim.cmd("normal! zE")
    for _, fold in ipairs(board.folds) do
      vim.cmd(("%d,%dfold"):format(fold.start, fold.finish))
      if board.open[fold.key] then
        vim.cmd(("%dfoldopen"):format(fold.start))
      end
    end
  end)
end

function M.foldtext()
  local board = boards[vim.b.yap_owner]
  local row = board and board.rows and board.rows[vim.v.foldstart]
  return row and OUTCOME[row.kind] and folded_summary(row) or vim.fn.getline(vim.v.foldstart)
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

-- ─── Board lifecycle ───────────────────────────────────────────────────────

local function install_keymaps(owner, board)
  local buf = board.buf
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

  local function toggle_fold()
    if vim.fn.foldlevel(vim.api.nvim_win_get_cursor(0)[1]) > 0 then
      vim.cmd("normal! za")
    end
  end
  vim.keymap.set("n", "za", toggle_fold, { buffer = buf, silent = true, desc = "yap: toggle guard entry" })
  vim.keymap.set("n", "<Tab>", toggle_fold, { buffer = buf, silent = true, desc = "yap: toggle guard entry" })
  -- A click on a closed row opens it; open content keeps native mouse
  -- behavior (matches the session buffer).
  vim.keymap.set("n", "<LeftMouse>", require("harness.ui.fold").mouse_left, {
    buffer = buf,
    expr = true,
    silent = true,
    desc = "yap: open guard row on click",
  })

  local function jump_approval()
    if board.approval_line then
      vim.api.nvim_win_set_cursor(0, { board.approval_line, 0 })
    end
  end
  for _, key in ipairs({ "]a", "[a" }) do
    vim.keymap.set("n", key, jump_approval, { buffer = buf, silent = true, desc = "yap: jump to parked approval" })
  end

  local function act(action)
    return function()
      local row = board.rows[vim.api.nvim_win_get_cursor(0)[1]]
      if row then
        action(row)
      end
    end
  end
  vim.keymap.set("n", "r", act(approve_row), { buffer = buf, silent = true, desc = "yap: approve guard row" })
  vim.keymap.set("n", "d", act(deny_row), { buffer = buf, silent = true, desc = "yap: deny guard row" })
  vim.keymap.set("n", "i", act(inspect_row), { buffer = buf, silent = true, desc = "yap: inspect guard row" })
  vim.keymap.set("n", "Y", act(copy_bash_command), { buffer = buf, silent = true, desc = "yap: copy bash command" })
  vim.keymap.set("n", "a", function()
    M.toggle_auto_accept(owner)
  end, { buffer = buf, silent = true, desc = "yap: toggle per-session auto-accept" })
end

--- Toggle the owning session's drawer, above its live tail when it is open.
function M.toggle(buf)
  local owner = harness().session_of(buf or vim.api.nvim_get_current_buf())
  if not owner then
    return
  end
  owner = board_owner(owner)
  local board = ensure_board(owner)
  local tail = drawer.win_in_tab(harness().tail_buffer(owner))
  local anchor = tail or drawer.owner_window(owner)
  local win = drawer.open_at(board.buf, drawer.half_screen(anchor), nil, tail and "above" or "below", anchor)
  if not win then
    return
  end
  vim.wo[win].winbar = "%!v:lua.require'harness.ui.guard'.winbar()"
  vim.wo[win].statusline = hint_statusline()
  render(owner, board)
  install_keymaps(owner, board)
  apply_folds(board, win)
  local pending = pending_rows(owner)
  board.parked = pending[1] and pending[1].ev or nil
  vim.api.nvim_win_set_cursor(win, { board.approval_line or 1, 0 })
end

--- Auto-accept is session-lifetime only. Turning it on sweeps the session's
--- own parked request and every running subagent's, so a parent's auto-accept
--- covers the whole conversation it delegates.
function M.toggle_auto_accept(owner)
  owner = board_owner(owner)
  state.auto_accept[owner] = not state.auto_accept[owner] or nil
  if state.auto_accept[owner] then
    -- Sweep the owner's own parked request and every subagent's, so a parent's
    -- auto-accept covers the whole conversation it delegates.
    if state.pending_approvals[owner] then
      harness().answer_approval(owner, true, true)
    end
    local children = state.subagent_children[owner]
    if children then
      for _, child in pairs(children) do
        if vim.api.nvim_buf_is_valid(child) and state.pending_approvals[child] then
          harness().answer_approval(child, true, true)
        end
      end
    end
    M.touch(owner)
  else
    M.touch(owner)
  end
end

--- Refresh a visible board. A new approval retakes focus within its drawer;
--- otherwise keep the cursor on the same entry, without stealing window focus.
function M.touch(owner)
  owner = board_owner(owner)
  local buf = M.buf(owner)
  local win = buf and vim.fn.win_findbuf(buf)[1]
  if not win then
    return
  end
  local board = boards[owner]
  local cur = vim.api.nvim_win_get_cursor(win)[1]
  local row = board.rows[cur]
  local pending = pending_rows(owner)
  local first_ev = pending[1] and pending[1].ev or nil
  local fresh = first_ev and first_ev ~= board.parked
  board.parked = first_ev
  capture_folds(board, win)
  local key_lines = render(owner, board)
  apply_folds(board, win)
  local line = fresh and board.approval_line or (row and key_lines[row.key]) or 1
  vim.api.nvim_win_set_cursor(win, { line, 0 })
  util.redraw_status()
end

return M
