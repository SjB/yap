-- Status badges for session units: one leading badge per tool region or
-- frontmatter block, chosen by precedence and drawn as a two-cell glyph in
-- the sign column. The sign rides an extmark at the unit's heading line, so it
-- shows whether the unit is folded or open and tracks edits/undo on its own.
-- Folding triggers a resync (fold.reconcile) but does not own the badge:
-- fold.text and the sign column share the same resolver.

local M = {}

local structure = require("harness.model.structure")
local parse = structure.parse
local lower_bound = structure.lower_bound
local tool_region = structure.tool_region
local HEAD = structure.HEAD
local TOOL_OPEN = structure.TOOL_OPEN

-- Badge precedence: one leading badge per unit, the highest wins. Lower rank
-- wins; a unit that qualifies for several shows only the one that matters
-- most. An abnormal outcome always beats a guard decision, so a denied bash
-- that then errored shows the error badge, never the denial.
local RANK = {
  error = 1,
  timeout = 2,
  exit = 3,
  denied = 4,
  approved = 5,
  cleared = 6,
  forked = 7,
  -- A skill read is informational: any abnormal outcome or guard decision
  -- (a denied read, an error) outranks it.
  skill = 8,
  -- A compaction cut marker is informational, below every tool outcome.
  compact = 9,
}

-- `kind` selects the sign-column glyph; `n` carries the suffix (a denial
-- count). `label` stays text for the symbol picker.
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
-- sign glyph says which kind of failure it was; the full `[exit code N]`
-- line stays in the tool result body.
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

-- Guard decisions keyed by tool start. Returns candidate badges and the
-- latest decision timestamp (foldtext shows it). A guard timeout and a
-- process timeout share one color.
local function guard_candidates(p, start)
  local list = p.guard_decisions
  local lo = lower_bound(list, "tool_start", start)
  if not list[lo] or list[lo].tool_start > start then
    return nil, nil
  end
  local counts, date = {}, nil
  for i = lo, #list do
    local d = list[i]
    if d.tool_start > start then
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
  return cands, date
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
      -- Exit code 1 is the generic failure: show the ordinary error symbol,
      -- not a numbered exit glyph. The full `[exit code 1]` line stays in
      -- the tool result body.
      if code == 1 then
        return badge("error", "[Error] ", "YapBadgeError", RANK.error)
      end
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

-- A fork is a session-level fact, so it badges the frontmatter block.
local function frontmatter_candidates(p)
  for _, d in ipairs(p.events) do
    if d.kind == "session_forked" then
      return { badge("forked", "[Forked] ", "YapBadgeComment", RANK.forked) }
    end
  end
  return {}
end

--- A `read` whose target lies under skills_dir is a skill load, worth its own
--- marker. Detection keys off the tool header (name + arguments), so it uses
--- the transcript's own record and never guesses from result content.
local function normalize_path(p)
  if p:sub(1, 1) == "~" then
    p = vim.fn.expand(p)
  end
  return vim.fs.normalize(p):gsub("/+$", "")
end

-- The read tool accepts a trailing :START-END line range on the path; strip
-- it before comparing, mirroring agent/tools/read.go's splitPathRange.
local function strip_line_range(p)
  local colon = p:match("^.*():")
  if not colon then
    return p
  end
  local suffix = p:sub(colon + 1)
  if suffix:match("^%d+$") or suffix:match("^%d+%-%d*$") or suffix:match("^%d*%-%d+$") then
    return p:sub(1, colon - 1)
  end
  return p
end

-- Decode a tool region's header JSON from just the header lines (single-line
-- form, or the few JSON lines of a pretty-printed multi-line header). A
-- targeted fetch keeps badge sync off the streaming critical path, where a
-- full-buffer read per reconcile would cost O(n) on every append. Kept in
-- sync with structure.decode_header, which decodes the same JSON from a full
-- line list.
local function tool_header(buf, r)
  if not r.header_finish then
    return nil
  end
  local lines = vim.api.nvim_buf_get_lines(buf, r.start - 1, r.header_finish, false)
  local text
  if r.header_finish == r.start then
    text = (lines[1] or ""):match("^<!%-%- yap:tool (.+) %-%->%s*$")
  else
    local acc = {}
    for i = 2, #lines - 1 do
      acc[#acc + 1] = lines[i]
    end
    text = table.concat(acc, "\n")
  end
  if not text then
    return nil
  end
  local ok, h = pcall(vim.json.decode, text)
  if ok and type(h) == "table" and h.id and h.name then
    return h
  end
  return nil
end

local function skill_candidate(p, buf, start)
  local r = tool_region(p, start)
  if not r then
    return nil
  end
  local h = tool_header(buf, r)
  if not h or h.name ~= "read" then
    return nil
  end
  local args = h.arguments
  local path = type(args) == "table" and (args.file_path or args.path) or nil
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local dir = require("harness").config.skills_dir
  if not dir or dir == "" then
    return nil
  end
  dir = normalize_path(dir)
  path = normalize_path(strip_line_range(path))
  if path == dir or vim.startswith(path, dir .. "/") then
    return badge("skill", "[skill] ", "YapBadgeComment", RANK.skill)
  end
  return nil
end

--- The winning badge for a unit span, given its structural kind (the unit
--- list from structure.units). A unit that qualifies for several badges shows
--- only the highest-precedence one.
local function resolve(p, kind, start, finish, buf)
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
    local guard = guard_candidates(p, start)
    if guard then
      for _, c in ipairs(guard) do
        cands[#cands + 1] = c
      end
    end
    local cleared = cleared_candidate(p, start)
    if cleared then
      cands[#cands + 1] = cleared
    end
    local skill = skill_candidate(p, buf, start)
    if skill then
      cands[#cands + 1] = skill
    end
  elseif kind == "region:compact" then
    cands[#cands + 1] = badge("compact", "[Compact] ", "YapBadgeComment", RANK.compact)
  end
  return pick_badge(cands)
end

-- Sign-column glyph per badge kind. nerd_font=true uses Nerd Font v3 glyphs
-- from the same family as the winbar icons; nerd_font=false uses the
-- plain-Unicode fallback. The second cell carries the mnemonic suffix (a
-- denial count, `a` for an auto-approval) when it fits.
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
      approved = "󰄬", -- nf-md-check
      auto_approved = "󰄬", -- nf-md-check
      cleared = "󰃢", -- nf-md-broom
      forked = "󰓁", -- nf-md-source-fork
      skill = "󱓷", -- nf-md-book-open-variant
      compact = "󰁄", -- nf-md-arrow_collapse_all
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
    approved = "✓",
    auto_approved = "✓",
    cleared = "⌫",
    forked = "⑂",
    skill = "§",
    compact = "⤢",
  }
end

-- The two-cell sign for a badge: the glyph plus, where it still fits and
-- carries meaning, one mnemonic cell.
local function sign_text(b)
  local base = glyphs()[b.kind == "exit" and ("exit_" .. exit_kind(b.n)) or b.kind]
  if not base then
    return nil
  end
  if b.kind == "denied" then
    local n = b.n
    if n and n > 1 and n <= 9 then
      return base .. tostring(n)
    end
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
--- event lists and the frontmatter block scans the short event list — but
--- written only when the value changes, keeping the C round-trips off the
--- streaming critical path. A unit with no badge clears any prior sign.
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
    local win = resolve(p, u.kind, u.start, u.finish, buf)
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
  local b = resolve(p, kind, start, finish, buf)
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
