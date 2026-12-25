package turn

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/wire"
)

func codemodeBridge(allowed *[]string) tools.CodemodeBridge {
	return tools.CodemodeBridge{
		Tools: func() []*tools.Tool {
			var callable []*tools.Tool
			for _, tool := range tools.All() {
				if scriptCallable(tool.Name, allowed) {
					callable = append(callable, tool)
				}
			}
			return callable
		},
		Parallel: func(name string, args json.RawMessage) bool {
			return parallelTools[name] && tools.Match(name, args) == ""
		},
		Call: func(ctx context.Context, name string, args json.RawMessage) (string, error) {
			return callNested(ctx, name, args, allowed)
		},
	}
}

func scriptCallable(name string, allowed *[]string) bool {
	return name != "codemode" && name != "subagent" && allowedTool(name, allowed)
}

func callNested(ctx context.Context, name string, args json.RawMessage, allowed *[]string) (string, error) {
	fail := func(err error) (string, error) {
		text := safety.Scrub(err.Error())
		emitCodemodeCall(name, args, "", text)
		return "", fmt.Errorf("%s", text)
	}
	if err := ctx.Err(); err != nil {
		return fail(err)
	}
	if name == "codemode" || name == "subagent" {
		return fail(fmt.Errorf("a script cannot call %s", name))
	}
	if !scriptCallable(name, allowed) {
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
	if err := ctx.Err(); err != nil {
		return fail(err)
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
