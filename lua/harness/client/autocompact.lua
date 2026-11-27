-- Auto-compaction: keep a long session inside the context window by running
-- the same visible recipe as :YapCompact when the conversation outgrows the
-- budget. There is no hidden anchor and no second model: the summary is a
-- normal # @assistant turn sent through the session's own model, and deleting
-- the superseded history stays an ordinary, undoable buffer edit the user
-- opts into (see |yap-compact|).

local M = {}

local state = require("harness.state")
local structure = require("harness.model.structure")
local util = require("harness.util")
local maintain = require("harness.session.maintain")

-- Rough, deterministic size estimate: ~4 bytes per token. It drives a budget
-- trigger, not billing, so precision is not load-bearing.
local BYTES_PER_TOKEN = 4

--- Estimate the token count of the conversation below the last cut marker
--- (or below the system block when there is none) — the part a compaction can
--- shrink. The system block itself is excluded because deleting history never
--- removes it, and a cut marker resets the budget: the summary below it stays
--- in the request, so it counts.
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

--- Run after a turn completes. When the conversation below the system block
--- has outgrown the budget, schedule the :YapCompact recipe on this buffer
--- (append the summary prompt and send). `was_compact` is true when the turn
--- that just finished was itself a compaction summary, so it must not
--- re-trigger. When `postpone_tokens` is set, the recipe first offers to
--- postpone (compact now is the default on dismiss) instead of firing at
--- once. The recipe is deferred to the next event-loop tick so the turn's own
--- completion bookkeeping finishes first.
function M.after_turn(buf, was_compact)
  local cfg = require("harness").config.auto_compact or {}
  if not cfg.enabled then
    return
  end
  if was_compact then
    return
  end
  if not vim.api.nvim_buf_is_valid(buf) or state.running[buf] then
    return
  end
  local tail = M.tail_tokens(buf)
  local budget = cfg.budget_tokens or 0
  local postpone_until = state.compact_postpone[buf] or 0
  if tail < math.max(budget, postpone_until) then
    return
  end
  local function compact_now()
    state.compact_postpone[buf] = nil
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(buf) and not state.running[buf] then
        maintain.compact_buf(buf)
      end
    end)
  end
  local step = cfg.postpone_tokens or 0
  if step <= 0 then
    compact_now()
    return
  end
  vim.ui.select({ "Compact now", "Postpone (" .. util.fmt_tokens(step) .. " more)" }, {
    prompt = "yap: context near limit — compact now, or postpone?",
  }, function(choice)
    if not vim.api.nvim_buf_is_valid(buf) or state.running[buf] then
      return
    end
    if choice and choice:sub(1, 8) == "Postpone" then
      state.compact_postpone[buf] = tail + step
      return
    end
    compact_now()
  end)
end

return M
