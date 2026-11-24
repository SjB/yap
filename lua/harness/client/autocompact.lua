-- Auto-compaction: bound the per-send request without deleting anything from
-- the session file.
--
-- A `yap:compact` marker region is the anchor: the history above it is
-- superseded, its body is the summary that replaces that history at send
-- time. The Go document server (agent/document/messages.go) drops everything
-- above the anchor and emits the summary when it flattens the transcript, so
-- the buffer keeps the full conversation while the request stays bounded.
--
-- The trigger runs silently at turn completion: when the conversation below
-- the last anchor (or below the system block) outgrows `budget_tokens`, the
-- next idle moment folds it. `mode = "summary"` asks the `flash` model group
-- for a summary and stores it in the anchor body; `mode = "truncate"` inserts
-- an empty anchor, dropping the history from the request with no model call
-- and no summary. The summary is plain prose, sanitized so it cannot close
-- the region early (`-->`) or read as a message boundary (`# @role`).

local M = {}

local structure = require("harness.model.structure")
local config = require("harness.config")
local state = require("harness.state")

local function harness()
  return require("harness")
end

-- Rough, deterministic size estimate: ~4 bytes per token. It drives a budget
-- trigger, not billing, so precision is not load-bearing.
local BYTES_PER_TOKEN = 4

-- The summary lives inside an HTML comment in the buffer, so it must be
-- plain prose: no `-->`, no `# @role` heading, no yap marker, no colon.
local COMPACT_SYSTEM = [[Summarize the conversation below into a compact summary that preserves all facts, decisions, open todos, and current file state. The summary replaces the conversation, so the user continues with only this summary as context.

Rules:
- Plain prose or simple bullets only
- No colon character anywhere (it breaks YAML frontmatter)
- No Markdown headings, code fences, or HTML comments
- No line starting with "# @"
Return only the summary.]]

-- The 1-based line a fresh anchor sits at: the trailing `# @user` heading,
-- so the anchor splits "everything before the prompt" from "the prompt and
-- whatever follows". 0 when the buffer has no user prompt.
local function anchor_line(buf)
  local headings = structure.parse(buf).headings
  local last = headings[#headings]
  if last and last.role == "user" then
    return last.line
  end
  return 0
end

--- Estimate the token count of the conversation below the last compaction
--- anchor. With no anchor, the tail starts after the system block, which an
--- anchor can never shrink — so it must not count toward the budget.
function M.tail_tokens(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return 0
  end
  local p = structure.parse(buf)
  local cut = 0 -- 0-based index of the first tail line
  for _, r in ipairs(p.regions) do
    if r.kind == "compact" then
      cut = math.max(cut, r.finish or r.start)
    end
  end
  if cut == 0 then
    if p.headings[1] and p.headings[1].role == "system" then
      cut = p.headings[2] and (p.headings[2].line - 1) or p.count
    else
      cut = p.frontmatter or 0
    end
  end
  local lines = vim.api.nvim_buf_get_lines(buf, cut, -1, false)
  return math.floor(#table.concat(lines, "\n") / BYTES_PER_TOKEN)
end

-- Neutralize the two constructs that terminate or split the compact region
-- early: `-->` closes the comment, and a `# @role` line bounds it.
local function sanitize_line(line)
  line = line:gsub("%-%->", "-- >")
  if line:match("^# @") or line:match("^%s*<!%-%-") then
    line = "\\" .. line
  end
  return line
end

-- The anchor body from a flash answer: strip any markers the model emitted,
-- trim blank edges, sanitize, and reject an empty result (an empty anchor is
-- truncation, which `mode` chooses explicitly).
local function summary_lines(stdout)
  local text = structure.strip_markers(stdout or "")
  text = text:gsub("^\n+", ""):gsub("\n+$", "")
  if text == "" then
    return nil
  end
  local out = {}
  for line in text:gmatch("([^\n]*)\n?") do
    out[#out + 1] = sanitize_line(line)
  end
  while #out > 0 and out[#out] == "" do
    out[#out] = nil
  end
  if #out == 0 then
    return nil
  end
  return out
end

--- Insert a `yap:compact` anchor (and its summary body) before the trailing
--- user prompt. The history above stays in the buffer and the file; only the
--- send-time flattening treats it as superseded.
function M.insert_anchor(buf, body)
  if not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local line = anchor_line(buf)
  if line == 0 then
    return false
  end
  local block = { "<!-- yap:compact" }
  for _, l in ipairs(body or {}) do
    block[#block + 1] = l
  end
  block[#block + 1] = "-->"
  block[#block + 1] = ""
  local fold = require("harness.ui.fold")
  fold.before_change(buf)
  vim.api.nvim_buf_set_lines(buf, line - 1, line - 1, false, block)
  fold.after_append(buf)
  require("harness.session").save(buf)
  return true
end

-- The history to summarize: every non-system message except the trailing user
-- prompt (the question being typed, which stays in the tail).
local function history_messages(messages)
  local out = {}
  for _, m in ipairs(messages) do
    if m.role ~= "system" then
      out[#out + 1] = m
    end
  end
  if out[#out] and out[#out].role == "user" then
    out[#out] = nil
  end
  return out
end

local function history_text(messages)
  local parts = {}
  for _, m in ipairs(messages) do
    parts[#parts + 1] = ("[%s]\n%s"):format(m.role, m.content)
  end
  return table.concat(parts, "\n\n")
end

--- Generate the summary with the `flash` model group and insert the anchor
--- once it arrives. A failure surfaces as a warning rather than silently
--- doing nothing, so an over-budget session is never left uncompacted without
--- telling the user why. The only silent skip is a buffer that is gone or
--- mid-turn: the next completion retries then.
local function summarize(buf, messages)
  local provider, model = config.group("flash")
  local history = provider and history_messages(messages) or {}
  if not provider then
    state.compacting[buf] = nil
    vim.notify("yap: auto-compact skipped (no flash model configured)", vim.log.levels.WARN)
    return
  end
  if #history == 0 then
    state.compacting[buf] = nil
    return
  end
  local payload = vim.json.encode({
    messages = {
      { role = "system", content = COMPACT_SYSTEM },
      { role = "user", content = history_text(history) },
    },
    tools = {},
  }) .. "\n"
  vim.system(
    { harness().config.bin, "send", "--provider", provider, "--model", model },
    { stdin = payload, text = true, timeout = 120000 },
    vim.schedule_wrap(function(result)
      state.compacting[buf] = nil
      if not vim.api.nvim_buf_is_valid(buf) or state.running[buf] then
        return
      end
      if result.code ~= 0 then
        local err = (result.stderr or ""):gsub("%s+$", "")
        if err == "" then
          err = "exit " .. tostring(result.code)
        end
        vim.notify("yap: auto-compact summary failed: " .. err, vim.log.levels.WARN)
        return
      end
      local body = summary_lines(result.stdout)
      if body then
        M.insert_anchor(buf, body)
      else
        vim.notify("yap: auto-compact summary was empty; history kept", vim.log.levels.WARN)
      end
    end)
  )
end

--- Run after a turn completes: if the conversation below the last anchor has
--- outgrown the budget, compact it. `mode = "truncate"` inserts an empty
--- anchor synchronously; `mode = "summary"` asks the flash model first.
function M.after_turn(buf)
  local cfg = harness().config.auto_compact or {}
  local mode = cfg.mode or "off"
  if mode ~= "summary" and mode ~= "truncate" then
    return
  end
  if not vim.api.nvim_buf_is_valid(buf) or state.running[buf] then
    return
  end
  if M.tail_tokens(buf) < (cfg.budget_tokens or 0) then
    return
  end
  if state.compacting[buf] then
    return
  end
  if mode == "truncate" then
    M.insert_anchor(buf, {})
    return
  end
  -- summary: the history to fold is the flattened conversation (the Go
  -- server already applied any earlier anchors). Without a document server
  -- there is no flattened source, so this turn stays uncompacted and says so.
  local document = require("harness.model.document")
  local messages = document.messages(buf)
  if not messages then
    vim.notify("yap: auto-compact skipped (no document server attached)", vim.log.levels.WARN)
    return
  end
  state.compacting[buf] = true
  summarize(buf, messages)
end

return M
