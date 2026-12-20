package turn

import (
	"encoding/json"
	"testing"

	"boers.email/yap/agent/llm"
)

func TestParallelSubagentCannotBypassParentTools(t *testing.T) {
	allowed := []string{"subagent", "read", "mcp_example"}
	for _, name := range []string{"bash", "mcp_other_query", "mcp_example_query"} {
		t.Run(name, func(t *testing.T) {
			args, err := json.Marshal(map[string]any{"system": "Scout", "task": "look", "tools": []string{name}})
			if err != nil {
				t.Fatal(err)
			}
			call := llm.ToolCall{Name: "subagent", Input: args}
			if isParallelRound([]llm.ToolCall{call, call}, &allowed) {
				t.Fatal("denied delegation bypassed callTool via parallel execution")
			}
			res := callTool(call, &allowed)
			if res.result != "error: subagent tool \""+name+"\" is not permitted by the parent" {
				t.Fatal(res.result)
			}
		})
	}
	call := llm.ToolCall{Name: "subagent", Input: json.RawMessage(`{"system":"Scout","task":"look","tools":["read"]}`)}
	if !isParallelRound([]llm.ToolCall{call, call}, &allowed) {
		t.Fatal("permitted delegations lost parallel execution")
	}
	if !isParallelRound([]llm.ToolCall{call, call}, nil) {
		t.Fatal("unrestricted delegations lost parallel execution")
	}
}
