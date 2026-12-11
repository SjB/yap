package turn

import (
	"sort"
	"strings"

	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/render"
	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/wire"
)

// Only read-only, independent tools may share a model round. In particular,
// never speculate about whether two shell commands or edits commute.
var parallelTools = map[string]bool{
	"read": true, "search": true, "glob": true,
	"fetch": true, "models": true, "sessions": true,
}

var delegatingTools = map[string]bool{
	"subagent": true,
}

const maxConcurrentTasks = 4

func isParallelRound(calls []llm.ToolCall, allowed *[]string) bool {
	if len(calls) <= 1 {
		return false
	}
	for _, call := range calls {
		if !parallelTools[call.Name] && !delegatingTools[call.Name] {
			return false
		}
		if !allowedTool(call.Name, allowed) {
			return false
		}
		if tools.Match(call.Name, call.Input) != "" {
			return false
		}
	}
	return true
}

type taskResult struct {
	result, ui string
	outcome    *wire.ToolOutcome
}

// staticGate runs a tool's deterministic guard rules before it executes. A
// matching rule pauses for approval; no rule means the call runs. It returns
// a non-empty denial string (an error the model sees) when approval is
// refused or unavailable.
func staticGate(call llm.ToolCall) string {
	if reason := tools.Match(call.Name, call.Input); reason != "" {
		approved, err := wire.RequestApproval(safety.Scrub(string(call.Input)), call.Name, reason)
		if err != nil {
			return "error: " + err.Error()
		}
		if !approved {
			return "error: " + call.Name + " rejected by user"
		}
	}
	return ""
}

func allowedTool(name string, allowed *[]string) bool {
	if allowed == nil {
		return true
	}
	for _, n := range *allowed {
		if n == name {
			return true
		}
	}
	return false
}

// availableTools lists the tool names the model was offered, so an unknown-tool
// error can show the valid set and let the model self-correct in one step.
// allowed == nil means every registered tool was offered.
func availableTools(allowed *[]string) string {
	var names []string
	if allowed == nil {
		for _, t := range tools.All() {
			names = append(names, t.Name)
		}
	} else {
		names = append(names, *allowed...)
	}
	sort.Strings(names)
	return strings.Join(names, ", ")
}

func runTool(tool *tools.Tool, call llm.ToolCall) taskResult {
	result, ui, outcome, err := tool.RunOutcome(call.Input)
	if err != nil {
		result, ui = "error: "+err.Error(), ""
		if outcome == nil {
			outcome = wire.AbnormalOutcome("error")
		}
	} else {
		result = render.FenceResult(call.Name, string(call.Input), result)
	}
	return taskResult{result: safety.Scrub(result), ui: ui, outcome: outcome}
}

func callTool(call llm.ToolCall, allowed *[]string) taskResult {
	if !allowedTool(call.Name, allowed) {
		return taskResult{result: "error: unknown tool " + call.Name + "; available tools: " + availableTools(allowed), outcome: wire.AbnormalOutcome("error")}
	}
	tool, ok := tools.Get(call.Name)
	if !ok {
		if err := autoactivateMCP(call.Name); err != nil {
			return taskResult{result: safety.Scrub("error: " + err.Error()), outcome: wire.AbnormalOutcome("error")}
		}
		tool, ok = tools.Get(call.Name)
		if !ok {
			return taskResult{result: "error: unknown tool " + call.Name + "; available tools: " + availableTools(allowed), outcome: wire.AbnormalOutcome("error")}
		}
	}
	if denial := staticGate(call); denial != "" {
		return taskResult{result: denial}
	}
	return runTool(tool, call)
}
