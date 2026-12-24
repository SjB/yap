package turn

import (
	"encoding/json"
	"fmt"
	"strings"

	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/wire"
)

// callNested runs one tool call made by a codemode script. The result is the
// tool's text, not a transcript fence, and the call does not emit tool_call.
func callNested(name string, args json.RawMessage, allowed *[]string) (string, error) {
	fail := func(err error) (string, error) {
		emitCodemodeCall(name, args, "", err.Error())
		return "", err
	}
	if name == "codemode" || name == "subagent" {
		return fail(fmt.Errorf("a script cannot call %s", name))
	}
	if !allowedTool(name, allowed) {
		return fail(fmt.Errorf("unknown tool %s; available tools: %s", name, availableTools(allowed)))
	}
	tool, ok := tools.Get(name)
	if !ok {
		if err := autoactivateMCP(name); err != nil {
			return fail(err)
		}
		tool, ok = tools.Get(name)
		if !ok {
			return fail(fmt.Errorf("unknown tool %s; available tools: %s", name, availableTools(allowed)))
		}
	}
	call := llm.ToolCall{Name: name, Input: args}
	if denial := staticGate(call); denial != "" {
		return fail(fmt.Errorf("%s", strings.TrimPrefix(denial, "error: ")))
	}
	result, _, _, err := tool.RunOutcome(args)
	if err != nil {
		return fail(err)
	}
	result = safety.Scrub(result)
	emitCodemodeCall(name, args, result, "")
	return result, nil
}

func emitCodemodeCall(name string, args json.RawMessage, result, errText string) {
	ev := map[string]any{
		"type":   "codemode_call",
		"name":   name,
		"args":   safety.Scrub(string(args)),
		"bytes":  len(result),
		"result": result,
	}
	if errText != "" {
		ev["error"] = errText
	}
	wire.EmitEvent(ev)
}
