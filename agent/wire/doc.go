// Package wire is the agent's framed wire protocol and turn/process
// runtime: the newline-delimited JSON frame emitter (frames.go), the
// approval request/reply pair (approval.go), streamed tool execution with
// live tool_output/progress frames (toolrun.go), per-turn cancellation
// (turnctx.go), and process-group tracking for interrupting in-flight tool
// processes (procgroup.go).
//
// Everything Go emits to the frontend travels through frames.go; stderr is
// reserved for process logs. One channel means total ordering, so the
// frontend needs no cross-pipe completion barrier.
//
// # Channels and argv
//
// `yap serve` runs one persistent process per session buffer, so tool state
// (MCP connections, background jobs) and the native replay cache survive
// across turns (R-prompt-cache). Under it:
//
//   - stdin carries the Lua→Go records, one JSON Lines object each (below).
//   - stdout carries every Go→Lua frame; frames.go holds that vocabulary and
//     the error codes.
//   - stderr carries process logs only, nothing protocol-shaped. Malformed,
//     unexpected, or over-capacity serve records are logged there and do not
//     produce frames; records with a valid `turn` shape are queued and their
//     validation errors are framed when that queued turn runs.
//
// A turn is queued in a bounded FIFO (capacity 16) before it runs. The reader
// logs rejected records to stderr rather than emitting terminal frames without
// request IDs that could close the active Lua turn. A queued turn's validation
// error is framed only when that turn runs.
//
// The one-shot `yap send` inverts the framing: plain content on stdout and
// the frames on stderr.
//
// `yap serve --acp command [args...]` keeps the same UI framing and launches
// one ACP agent for the buffer. The turn uses provider "acp", the configured
// profile name as model, and the transcript ending at the user draft.
// Cancellation interrupts the ACP prompt. An approval_request with manual
// set requires explicit approval for that request.
//
// Parallel rounds on the framed content writer use tool_slot frames instead of
// text frames for their regions. tool_slot creates a complete empty region;
// tool_slot_state marks it running; tool_slot_result inserts rendered content
// before its closer. All slots are created in model order before dispatch,
// while results arrive in completion order. Slot IDs are unique within a turn,
// independent of provider call IDs. The frontend flushes pending text before
// creating slots and drops updates to deleted regions. Terminal handling
// settles unfinished slots. Plain send retains ordered, complete text regions.
//
// # Lua→Go records
//
// `turn` starts a turn and is the only record that runs one:
//
//	{"type":"turn","v":1,"provider":"...","model":"...", ...turn.Request}
//
// `v` must be 1 — any other version is rejected with CodeInvalidReq, and a
// malformed line with CodeParse — before anything else is looked at. The
// remaining fields are turn.Request (transcript or flattened messages,
// system, context, tools, cwd, assets_dir, cache_dir, sessions_dir), whose
// per-field meaning is documented in agent/turn/turn.go, plus `approval_seq`
// (the highest approval ID already in the session's audit log, so IDs stay
// unique across serve restarts).
//
// The rest are injections and replies to the current turn:
//
//   - {"type":"steer","text":...} — steer instructions for the next model
//     boundary; empty text cancels a pending steer.
//   - {"type":"model","provider":...,"model":...} — switch model mid-turn.
//   - {"type":"approval_result","id":...,"approved":bool} — the answer to an
//     approval_request frame.
//   - {"type":"subagent_result","id":...,"path":...} — the child session
//     exists (sent as soon as it is created, so a timeout or cancellation can
//     still point at it); a second one with "result" carries the final answer.
//   - {"type":"subagent_progress","id":...,"status":...} — liveness while the
//     child works (tool, output, text, approval); it resets the child's
//     inactivity deadline, or suspends it while the child waits for a human.
//   - {"type":"cancel"} — graceful stop: finish the current model response and
//     its tool calls, then stop before the next model step. Serve and its tool
//     state survive; a turn blocked waiting on a subagent aborts that wait
//     immediately (the frontend stops the child separately), so a stop never
//     hangs on the child's reply.
//
// A steer or model injection rides a one-slot channel polled at each model
// boundary, so the newest one wins; an injection that arrives while no turn is
// running is dropped, since the frontend degrades a missed steer into a
// follow-up turn itself.
//
// # Event payloads
//
// The nested object of an `event` frame is the audit/UI trail carried by the
// old `yap:event` lines. Its per-type payloads are documented where they are
// built: tool_start/tool_end in toolrun.go, approval_timeout in approval.go,
// subagent_timeout in agent/tools/subagent.go, tool_call/error in turn.go and
// main.go, and usage, turn_end, retry, model_change and tool_text_warning in
// agent/turn/turn.go.
package wire
