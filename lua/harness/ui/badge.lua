-- Status badges for session units: one leading badge per message, tool region
-- or frontmatter block, chosen by precedence and drawn as a two-cell glyph in
-- the sign column. The sign rides an extmark at the unit's heading line, so it
-- shows whether the unit is folded or open and tracks edits/undo on its own.
-- Folding triggers a resync (fold.reconcile) but does not own the badge: the
-- symbol picker (init.lua) shares the same resolver, so gutter and picker can
-- never disagree.

local M = {}

local structure = require("harness.model.structure")
local parse = structure.parse
local lower_bound = structure.lower_bound
local tool_region = structure.tool_region
local HEAD = structure.HEAD
local TOOL_OPEN = structure.TOOL_OPEN

-- Badge precedence: one leading badge per unit, the highest wins. Lower rank
-- wins; a unit that qualifies for several shows only the one that matters
-- most. The split between `denied` and `stopped` is the status/provenance
-- line: an abnormal outcome always beats a context badge, so an
-- auto-approved bash that exited 1 shows the exit badge, never auto-approved.
local RANK = {
  error = 1,
  timeout = 2,
  exit = 3,
  denied = 4,
  stopped = 5,
  cost_override = 6,
  approved = 7,
  cleared = 8,
  resumed = 9,
  forked = 10,
}

-- `kind` selects the sign-column glyph; `n` carries the suffix (exit code,
-- denial count). `label` stays text for the symbol picker.
local function badge(kind, label, hl, rank, n)
  return { kind = kind, label = label, hl = hl, rank = rank, n = n }
end

local function pick_badge(cands)
  local best
  for _, c in ipairs(cands) do
    if c and (not best or c.rank < best.rank) then
      best = c
    end
  end
  return best
end

-- Exit codes carry meaning, not just "nonzero": bash reports 126 (found but
-- not executable), 127 (not found) and 128+N (killed by signal N), and the
-- Go runner reports -1 when the process itself was killed by a signal. The
-- sign glyph says which kind of failure it was; the second cell keeps the
-- actual number when it is a single digit, and the full `[exit code N]` line
-- stays in the tool result body for every other code.
local function exit_kind(code)
  if code and code < 0 then
    return "killed"
  elseif code == 126 then
    return "not_executable"
  elseif code == 127 then
    return "not_found"
  elseif code and code >= 128 then
    return "killed"
  end
  return "failed"
end

-- Human words for the exit badge's symbol-picker label.
local EXIT_WORD = {
  failed = "failed",
  not_found = "not found",
  not_executable = "not executable",
  killed = "killed by signal",
}

-- Guard decisions keyed by tool start (tool units) or line within a range
-- (assistant units). Returns candidate badges and, for tool units, the latest
-- decision timestamp (foldtext shows it). A guard timeout and a process
-- timeout share one color.
local function guard_candidates(p, start, finish, tool)
  local list = p.guard_decisions
  local key = tool and "tool_start" or "line"
  local lo = lower_bound(list, key, start)
  local last = tool and start or finish
  if not list[lo] or list[lo][key] > last then
    return nil, nil
  end
  local counts, date = {}, nil
  for i = lo, #list do
    local d = list[i]
    if d[key] > last then
      break
    end
    counts[d.outcome] = (counts[d.outcome] or 0) + 1
    date = d.ts or date
  end
  local cands = {}
  local function add(outcome, kind, label, hl, rank)
    local n = counts[outcome]
    if n then
      cands[#cands + 1] = badge(kind, "[" .. label .. (n > 1 and " ×" .. n or "") .. "] ", hl, rank, n)
    end
  end
  add("timeout", "timeout", "Timed out", "YapBadgeError", RANK.timeout)
  add("denied", "denied", "Denied", "YapBadgeError", RANK.denied)
  add("auto-approved", "auto_approved", "Auto-approved", "YapBadgeComment", RANK.approved)
  add("approved", "approved", "Approved", "YapBadgeComment", RANK.approved)
  return cands, tool and date or nil
end

--- An abnormal tool outcome's candidate badge, or nil when the tool completed
--- normally. Keyed by the tool region's start line.
local function outcome_candidate(p, tool_start)
  local list = p.tool_outcomes
  local i = lower_bound(list, "tool_start", tool_start)
  local d = list[i]
  if d and d.tool_start == tool_start then
    if d.outcome == "error" then
      return badge("error", "[Error] ", "YapBadgeError", RANK.error)
    elseif d.outcome == "timeout" then
      return badge("timeout", "[Timed out] ", "YapBadgeError", RANK.timeout)
    elseif d.outcome == "exit" then
      local code = d.code or 0
      local label = code < 0 and "[killed by signal] " or ("[exit %d: %s] "):format(code, EXIT_WORD[exit_kind(code)])
      return badge("exit", label, "YapBadgeWarn", RANK.exit, code)
    end
  end
  return nil
end

--- `[Cleared]` when :YapClear replaced this tool's result body.
local function cleared_candidate(p, tool_start)
  local r = tool_region(p, tool_start)
  if r and r.cleared then
    return badge("cleared", "[Cleared] ", "YapBadgeComment", RANK.cleared)
  end
  return nil
end

-- Events that badge an assistant message. A stop marker lands inside the
-- reply it cut short; a cost override and a resume marker sit in the block
-- that precedes the reply they describe.
local function assistant_candidates(p, start, finish)
  local cands = {}
  for _, d in ipairs(p.events) do
    if d.kind == "cost_override" and d.assistant == start then
      cands[#cands + 1] = badge("cost_override", "[Cost override] ", "YapBadgeWarn", RANK.cost_override)
    elseif d.kind == "turn_stopped" and d.line >= start and d.line <= finish then
      if d.outcome == "killed" then
        cands[#cands + 1] = badge("force_stopped", "[Force-stopped] ", "YapBadgeError", RANK.stopped)
      else
        cands[#cands + 1] = badge("stopped", "[Stopped] ", "YapBadgeWarn", RANK.stopped)
      end
    elseif d.kind == "session_resumed" and d.assistant == start then
      cands[#cands + 1] = badge("resumed", "[Resumed] ", "YapBadgeComment", RANK.resumed)
    end
  end
  return cands
end

-- A fork is a session-level fact, so it badges the frontmatter block.
local function frontmatter_candidates(p)
  for _, d in ipairs(p.events) do
    if d.kind == "session_forked" then
      return { badge("forked", "[Forked] ", "YapBadgeComment", RANK.forked) }
    end
  end
  return {}
end

--- The winning badge for a unit span, given its structural kind (the unit
--- list from structure.units). A unit that qualifies for several badges shows
--- only the highest-precedence one.
local function resolve(p, kind, start, finish)
  local cands = {}
  if kind == "message:frontmatter" then
    for _, c in ipairs(frontmatter_candidates(p)) do
      cands[#cands + 1] = c
    end
  elseif kind == "region:tool" then
    local outcome = outcome_candidate(p, start)
    if outcome then
      cands[#cands + 1] = outcome
    end
    local guard = guard_candidates(p, start, finish, true)
    if guard then
      for _, c in ipairs(guard) do
        cands[#cands + 1] = c
      end
    end
    local cleared = cleared_candidate(p, start)
    if cleared then
      cands[#cands + 1] = cleared
    end
  elseif kind == "message:assistant" then
    local guard = guard_candidates(p, start, finish, false)
    if guard then
      for _, c in ipairs(guard) do
        cands[#cands + 1] = c
      end
    end
    for _, c in ipairs(assistant_candidates(p, start, finish)) do
      cands[#cands + 1] = c
    end
  end
  return pick_badge(cands)
end

-- Sign-column glyph per badge kind. nerd_font=true uses Nerd Font v3 glyphs
-- from the same family as the winbar icons; nerd_font=false uses the
-- plain-Unicode fallback. The second cell carries the mnemonic suffix (exit
-- code, denial count, ! for a force-stop, a for an auto-approval) and is
-- dropped when a multi-digit code/count would not fit.
local function glyphs()
  if require("harness").config.nerd_font then
    return {
      error = "󰅙", -- nf-md-close-circle
      timeout = "󰗎", -- nf-md-clock-alert-outline
      exit_failed = "󰀨", -- nf-md-alert-circle
      exit_not_found = "󰍉", -- nf-md-magnify
      exit_not_executable = "󰌾", -- nf-md-lock
      exit_killed = "󰚌", -- nf-md-skull
      denied = "󰻌", -- nf-md-shield-alert
      stopped = "󰓛", -- nf-md-stop
      force_stopped = "󰓛", -- nf-md-stop
      cost_override = "󰇁", -- nf-md-currency-usd
      approved = "󰄬", -- nf-md-check
      auto_approved = "󰄬", -- nf-md-check
      cleared = "󰃢", -- nf-md-broom
      resumed = "󰑐", -- nf-md-refresh
      forked = "󰓁", -- nf-md-source-fork
    }
  end
  return {
    error = "✗",
    timeout = "⏱",
    exit_failed = "✗",
    exit_not_found = "?",
    exit_not_executable = "⊘",
    exit_killed = "†",
    denied = "⛔",
    stopped = "◼",
    force_stopped = "◼",
    cost_override = "$",
    approved = "✓",
    auto_approved = "✓",
    cleared = "⌫",
    resumed = "↻",
    forked = "⑂",
  }
end

-- The two-cell sign for a badge: the glyph plus, where it still fits and
-- carries meaning, one mnemonic cell.
local function sign_text(b)
  local base = glyphs()[b.kind == "exit" and ("exit_" .. exit_kind(b.n)) or b.kind]
  if not base then
    return nil
  end
  if b.kind == "exit" then
    local n = b.n
    if n and n >= 1 and n <= 9 then
      return base .. tostring(n)
    end
  elseif b.kind == "denied" then
    local n = b.n
    if n and n > 1 and n <= 9 then
      return base .. tostring(n)
    end
  elseif b.kind == "force_stopped" then
    return base .. "!"
  elseif b.kind == "auto_approved" then
    return base .. "a"
  end
  return base
end

-- The sign column draws its own background (SignColumn); a badge glyph must
-- tint only its foreground, never carry a Diagnostic/Comment background into
-- the gutter. Three Yap groups pull the semantic foreground (error / warn /
-- muted) while leaving the background to the sign column, so the badge cell
-- reads as part of the gutter rather than a raised chip.
local function attr(group, key)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
  if ok and hl and hl[key] then
    return hl[key]
  end
end

local function define_badge_hl()
  vim.api.nvim_set_hl(0, "YapBadgeError", { fg = attr("DiagnosticError", "fg") })
  vim.api.nvim_set_hl(0, "YapBadgeWarn", { fg = attr("DiagnosticWarn", "fg") })
  vim.api.nvim_set_hl(0, "YapBadgeComment", { fg = attr("Comment", "fg") })
end

define_badge_hl()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("YapBadgeHl", { clear = true }),
  callback = define_badge_hl,
})

local ns = vim.api.nvim_create_namespace("yap.badge.sign")
local badges = {} -- buf -> { signs = extmark id -> "text\0hl" }

--- Re-sync every unit's sign-column badge. Called by fold.reconcile after the
--- projection pass. Recomputed on every call — tool units binary-search the
--- event lists and assistant units scan the short stop/cost/resume/fork event
--- list — but written only when the value changes, keeping the C round-trips
--- off the streaming critical path. A unit with no badge clears any prior sign.
function M.sync(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local s = badges[buf]
  if not s then
    s = { signs = {} }
    badges[buf] = s
  end
  local p = parse(buf)
  -- Live badge extmarks by start line (invalidated marks are skipped). One
  -- unit starts per line — a heading line is never a region line — so the
  -- row alone identifies the unit's mark.
  local at = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})) do
    at[mark[2] + 1] = mark[1]
  end
  for _, u in ipairs(structure.units(p)) do
    local win = resolve(p, u.kind, u.start, u.finish)
    local text = win and sign_text(win) or ""
    local hl = win and win.hl or nil
    local key = text .. "\0" .. (hl or "")
    local id = at[u.start]
    if id or text ~= "" then
      if not id then
        id = vim.api.nvim_buf_set_extmark(buf, ns, u.start - 1, 0, {
          end_row = u.start - 1,
          end_col = 1,
          right_gravity = true,
          end_right_gravity = false,
          invalidate = true,
          undo_restore = true,
        })
      end
      if s.signs[id] ~= key then
        vim.api.nvim_buf_set_extmark(buf, ns, u.start - 1, 0, {
          id = id,
          sign_text = text,
          sign_hl_group = hl,
        })
        s.signs[id] = key
      end
    end
  end
end

--- The single leading badge for an assistant message. The symbol picker and
--- the sign column share this resolver, so they never disagree.
function M.assistant(buf, start, finish)
  return resolve(parse(buf), "message:assistant", start, finish)
end

--- The sign-column badge for a span: `{ text, hl }`, or nil when the span has
--- none. The structural kind is detected from the first line; this is the
--- read API for tests, while the live column is driven by sync().
function M.sign(buf, start, finish)
  local p = parse(buf)
  local first = vim.api.nvim_buf_get_lines(buf, start - 1, start, false)[1] or ""
  local kind
  if first:match("^%-%-%-%s*$") then
    kind = "message:frontmatter"
  elseif first:match(TOOL_OPEN) then
    kind = "region:tool"
  elseif first:match("^<!%-%-.*yap:(%a+)") then
    kind = "region:" .. (first:match("yap:(%a+)") or "comment")
  else
    kind = "message:" .. (first:match(HEAD) or "?")
  end
  local b = resolve(p, kind, start, finish)
  if not b then
    return nil
  end
  return { text = sign_text(b), hl = b.hl }
end

--- Drop a buffer's badge state (BufWipeout). The changedtick check already
--- invalidates on buffer-number reuse; this releases the entry sooner.
function M.clear(buf)
  badges[buf] = nil
end

M.guard_candidates = guard_candidates -- fold.text reads the tool decision time

vim.api.nvim_create_autocmd("BufWipeout", {
  group = vim.api.nvim_create_augroup("YapBadges", { clear = true }),
  callback = function(args)
    M.clear(args.buf)
  end,
})

return M
