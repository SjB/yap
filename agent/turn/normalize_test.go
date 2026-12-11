package turn

import (
	"testing"

	"boers.email/yap/agent/llm"
)

// TestNormalizeMessagesDropsReasoningAndMetadata: a provider switch cannot
// carry the old provider's opaque reasoning/metadata across the boundary
// (OpenAI encrypted_content, Anthropic signatures, DeepSeek reasoning_content),
// so normalizeMessages keeps only the provider-neutral text, tool calls and
// tool results.
func TestNormalizeMessagesDropsReasoningAndMetadata(t *testing.T) {
	in := []llm.Message{
		{Role: llm.RoleSystem, Content: []llm.Part{{Type: llm.PartText, Text: "sys"}}},
		{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "go"}}},
		{
			Role: llm.RoleAssistant,
			Content: []llm.Part{
				{Type: llm.PartReasoning, Text: "hidden thinking", ProviderOptions: map[string]any{"openai": map[string]any{"encryptedContent": "abc"}}},
				{Type: llm.PartToolCall, ToolCallID: "c1", ToolName: "bash", ToolInput: []byte(`{"command":"x"}`), ProviderOptions: map[string]any{"rawItem": map[string]any{"x": 1}}},
			},
			ProviderOptions: map[string]any{"itemId": "msg-1"},
		},
		{Role: llm.RoleTool, Content: []llm.Part{{Type: llm.PartToolResult, ToolCallID: "c1", ToolName: "bash", ToolOutput: "out"}}},
	}

	out := normalizeMessages(in)

	if len(out) != 4 {
		t.Fatalf("len = %d, want 4 (system, user, assistant, tool): %+v", len(out), out)
	}
	if out[0].Role != llm.RoleSystem || out[0].Content[0].Text != "sys" {
		t.Fatalf("system message mangled: %+v", out[0])
	}
	if out[1].Role != llm.RoleUser || out[1].Content[0].Text != "go" {
		t.Fatalf("user message mangled: %+v", out[1])
	}
	asst := out[2]
	if asst.ProviderOptions != nil {
		t.Fatalf("assistant ProviderOptions not cleared: %v", asst.ProviderOptions)
	}
	if len(asst.Content) != 1 {
		t.Fatalf("assistant content = %d parts, want 1 (tool call only): %+v", len(asst.Content), asst.Content)
	}
	tc := asst.Content[0]
	if tc.Type != llm.PartToolCall || tc.ToolCallID != "c1" || tc.ToolName != "bash" {
		t.Fatalf("tool call mangled: %+v", tc)
	}
	if tc.ProviderOptions != nil {
		t.Fatalf("tool call ProviderOptions not cleared: %v", tc.ProviderOptions)
	}
	tool := out[3]
	if tool.Role != llm.RoleTool || tool.Content[0].ToolOutput != "out" {
		t.Fatalf("tool result mangled: %+v", tool)
	}
}

// TestNormalizeMessagesDropsReasoningOnlyMessage: a message reduced to
// nothing once reasoning is dropped must not leave an empty assistant
// message behind (strict providers reject empty assistant turns).
func TestNormalizeMessagesDropsReasoningOnlyMessage(t *testing.T) {
	in := []llm.Message{
		{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "go"}}},
		{Role: llm.RoleAssistant, Content: []llm.Part{{Type: llm.PartReasoning, Text: "think"}}},
		{Role: llm.RoleAssistant, Content: []llm.Part{{Type: llm.PartText, Text: "answer"}}},
	}
	out := normalizeMessages(in)
	if len(out) != 2 {
		t.Fatalf("len = %d, want 2 (reasoning-only assistant dropped): %+v", len(out), out)
	}
	if out[1].Role != llm.RoleAssistant || out[1].Content[0].Text != "answer" {
		t.Fatalf("assistant answer mangled: %+v", out[1])
	}
}
