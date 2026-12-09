local M = {}

local state = require("harness.state")
local maintain = require("harness.session.maintain")

--- True when the just-finished turn's provider-reported context outgrew the
--- budget. `context_prompt` is the prompt size of that turn (always reported);
--- `context_window` is the catalog window (present only for catalogued models).
--- Use the token budget on every model, lowering it for smaller windows.
local function over_budget(buf, cfg)
  local t = state.last_turn[buf]
  local prompt = t and tonumber(t.context_prompt) or nil
  if not prompt or prompt <= 0 then
    return false
  end
  local budget = cfg.budget_tokens or 64000
  local window = t and tonumber(t.context_window) or nil
  if window and window > 0 then
    budget = math.min(budget, window * (cfg.budget_ratio or 0.75))
  end
  return prompt > budget
end

--- Run after a turn completes. When the conversation has outgrown the budget,
--- schedule a :YapClear on this buffer on the next event-loop tick so the
--- turn's own completion bookkeeping finishes first. Clearing is silent,
--- idempotent and undoable; each cleared body keeps a one-line audit-log
--- pointer, and the audit log keeps the full output.
function M.after_turn(buf)
  local cfg = require("harness").config.auto_clear or {}
  if not cfg.enabled then
    return
  end
  if not vim.api.nvim_buf_is_valid(buf) or state.running[buf] then
    return
  end
  if not over_budget(buf, cfg) then
    return
  end
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(buf) and not state.running[buf] then
      maintain.clear(buf, cfg.keep or 8, { silent = true })
    end
  end)
end

return M
