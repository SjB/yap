package turn

import (
	"bytes"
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
		Tools: func() []*tools.Tool { return scriptTools(allowed) },
		Parallel: func(name string, args json.RawMessage) bool {
			return parallelTools[name] && tools.Match(name, args) == ""
		},
		Call: func(ctx context.Context, name string, args json.RawMessage) (string, json.RawMessage, error) {
			return callNested(ctx, name, args, allowed)
		},
	}
}

// Take a consistent snapshot across MCP registration and activation. Pending
// entries are descriptors only; they are not registered or directly offered.
func scriptTools(allowed *[]string) []*tools.Tool {
	mcpRegistrationMu.Lock()
	defer mcpRegistrationMu.Unlock()
	var callable []*tools.Tool
	for _, tool := range tools.All() {
		if scriptCallable(tool.Name, allowed) {
			callable = append(callable, tool)
		}
	}
	for _, tool := range mcpMgr.PendingTools() {
		if _, registered := tools.Get(tool.Name); registered || !scriptCallable(tool.Name, allowed) {
			continue
		}
		callable = append(callable, &tools.Tool{
			Name: tool.Name, Description: tool.Description, Schema: tool.InputSchema,
			Namespace: tool.Server, LocalName: tool.LocalName, ScriptType: mcpScriptType,
		})
	}
	return callable
}

func scriptCallable(name string, allowed *[]string) bool {
	return name != "codemode" && name != "subagent" && allowedTool(name, allowed)
}

func callNested(ctx context.Context, name string, args json.RawMessage, allowed *[]string) (string, json.RawMessage, error) {
	fail := func(err error) (string, json.RawMessage, error) {
		text := safety.Scrub(err.Error())
		emitCodemodeCall(name, args, "", text)
		return "", nil, fmt.Errorf("%s", text)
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
	tool, registered := tools.Get(name)
	if !registered {
		if _, pending := mcpMgr.LazyServerFor(name); !pending {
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
	if !registered {
		if err := autoactivateMCP(name); err != nil {
			return fail(err)
		}
		var ok bool
		if tool, ok = tools.Get(name); !ok {
			return fail(fmt.Errorf("unknown tool %s; available tools: %s", name, availableTools(allowed)))
		}
	}
	result, raw, err := tool.RunScript(ctx, args)
	if err != nil {
		return fail(err)
	}
	result = safety.Scrub(result)
	if len(raw) > 0 {
		raw, err = scrubScriptJSON(name, raw)
		if err != nil {
			return fail(err)
		}
	}
	emitCodemodeCall(name, args, result, "")
	return result, raw, nil
}

const maxScriptToolJSON = 1 << 20

// Decode first so escapes cannot hide secrets and redaction never corrupts
// JSON. Reject oversized values rather than returning partial JSON.
func scrubScriptJSON(name string, raw json.RawMessage) (json.RawMessage, error) {
	limitMiB := maxScriptToolJSON >> 20
	if name == "bash" {
		// Bash already bounds decoded output to a 1 MiB window plus a
		// marker. JSON quoting can expand bytes up to sixfold.
		limitMiB = 7
	}
	if len(raw) > limitMiB<<20 {
		return nil, fmt.Errorf("structured tool result exceeds %d MiB", limitMiB)
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	var value any
	if !json.Valid(raw) || d.Decode(&value) != nil {
		return nil, fmt.Errorf("invalid structured tool result")
	}
	var scrub func(any) any
	scrub = func(value any) any {
		switch v := value.(type) {
		case string:
			return safety.Scrub(v)
		case []any:
			for i, item := range v {
				v[i] = scrub(item)
			}
		case map[string]any:
			clean := make(map[string]any, len(v))
			for key, item := range v {
				// Apply the same named-assignment rules to JSON fields,
				// regardless of whether their values are strings or objects.
				named := key + `: "yap_scrub_probe"`
				cleanKey := safety.Scrub(key)
				if !strings.HasSuffix(safety.Scrub(named), `"yap_scrub_probe"`) {
					clean[cleanKey] = "[REDACTED]"
				} else {
					clean[cleanKey] = scrub(item)
				}
			}
			return clean
		}
		return value
	}
	return json.Marshal(scrub(value))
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
