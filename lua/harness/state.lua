local M = {
  sessions = {}, -- buf -> true (every open yap session, for the global rollup)
  running = {}, -- buf -> active turn (owned by client.stream)
  servers = {}, -- buf -> vim.SystemObj (persistent serve backend)
  stopped = {}, -- buf -> true (manually interrupted turn)
  live = {}, -- buf -> most recently started running tool (fold elapsed readout)
  live_logs = {}, -- buf -> log path -> running log state (tool_output frames feed the tail)
  live_usage = {}, -- buf -> provider-reported usage accumulated during this turn
  errors = {}, -- buf -> error string (winbar + session picker)
  error_code = {}, -- buf -> wire error code (from turn_complete, for branchable handling)
  last_turn = {}, -- buf -> turn_end event (User YapTurnDone data)
  awaiting = {}, -- buf -> true (turn complete, awaiting user reply)
  steer = {}, -- buf -> pending steering text (sent mid-turn, not yet delivered)
  model_switch = {}, -- buf -> true (a mid-turn model switch is pending delivery)
  retrying = {}, -- buf -> { attempt, of } (the adapter is backing off before a retry)
  clear_queued = {}, -- buf -> keep count (a :YapClear queued to run after the turn)
  compact_queued = {}, -- buf -> instructions (a :YapCompact queued to run after the turn)
  subagent_children = {}, -- parent buf -> { request id -> child buf } (running subagents)
  subagent_done = {}, -- child buf -> function(success) to report its result
  subagent_since = {}, -- parent buf -> { child id -> uv.now() ms } (start of a child phase)
  subagent_phase = {}, -- parent buf -> { child id -> "status|detail" key }
  subagent_pending = {}, -- parent buf -> { child id -> partial mirrored tail line }
  subagent_last_signal = {}, -- parent buf -> { child id -> uv.now() ms } (throttle the progress signal)
  pending_approvals = {}, -- session buf -> approval_request awaiting an explicit answer
  last_tool_call = {}, -- session buf -> { id, occurrence } of the most recent tool call
  tool_call_counts = {}, -- session buf -> { [tool call id] = occurrences }
  settled_approvals = {}, -- session path -> in-memory resolved guard rows
  auto_accept = {}, -- session buf -> true (per-session auto-approve, guard board `a`)
}

function M.is_running(buf)
  return M.running[buf] ~= nil
end

return M
