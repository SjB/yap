package turn

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/wire"
)

func TestProviderToolDefsCodemode(t *testing.T) {
	t.Cleanup(func() { tools.SetCodemodeEnabled(false) })
	names := func() []string {
		var out []string
		for _, tool := range providerToolDefs(nil) {
			out = append(out, tool.Name)
		}
		return out
	}
	tools.SetCodemodeEnabled(false)
	if strings.Contains(strings.Join(names(), ","), "codemode") {
		t.Fatal("disabled turn offered codemode")
	}
	tools.SetCodemodeEnabled(true)
	joined := strings.Join(names(), ",")
	if !strings.Contains(joined, "codemode") {
		t.Fatal("enabled turn omitted codemode")
	}
	for _, tool := range providerToolDefs(nil) {
		if tool.Name != "codemode" {
			continue
		}
		if !strings.HasPrefix(tool.Description, "Prefer codemode when one tool call determines the next") {
			t.Errorf("offered description should lead with usage guidance: %s", tool.Description)
		}
		for _, want := range []string{"Do not write await", "Use direct tools for simple one-off calls"} {
			if !strings.Contains(tool.Description, want) {
				t.Errorf("offered description missing %q: %s", want, tool.Description)
			}
		}
	}
	allowed := []string{"codemode", "read"}
	tools.SetCodemodeEnabled(false)
	for _, tool := range providerToolDefs(&allowed) {
		if tool.Name == "codemode" {
			t.Fatal("allowlist cannot offer codemode while disabled")
		}
	}
	tools.SetCodemodeEnabled(true)
	only := []string{"read"}
	for _, tool := range providerToolDefs(&only) {
		if tool.Name == "codemode" {
			t.Fatal("allowlist without codemode still offered it")
		}
	}
	seen := false
	for _, tool := range providerToolDefs(&allowed) {
		if tool.Name == "codemode" {
			seen = true
		}
	}
	if !seen {
		t.Fatal("enabled allowlist omitted codemode")
	}
}

func TestCallToolRefusesDisabledCodemode(t *testing.T) {
	tools.SetCodemodeEnabled(false)
	t.Cleanup(func() { tools.SetCodemodeEnabled(false) })
	got := callTool(llm.ToolCall{Name: "codemode", Input: json.RawMessage(`{"source":"return 1"}`)}, nil)
	if !strings.HasPrefix(got.result, "error: codemode is disabled") {
		t.Fatalf("call: %q", got.result)
	}
	unknown := callTool(llm.ToolCall{Name: "missing_test_tool", Input: json.RawMessage(`{}`)}, nil)
	if strings.Contains(unknown.result, "codemode") {
		t.Fatalf("disabled tool advertised: %s", unknown.result)
	}
}

func TestCallNestedGatesAndAudits(t *testing.T) {
	const schema = `{"type":"object","properties":{"text":{"type":"string"}}}`
	if err := tools.RegisterRaw("codemode_probe", "probe", json.RawMessage(schema), func(json.RawMessage) (string, string, error) {
		return "api_key=supersecretvalue", "", nil
	}); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { tools.UnregisterPrefix("codemode_probe") })

	var frames bytes.Buffer
	old := wire.SetFrameWriter(&frames)
	oldReplies := wire.ApprovalReplies
	wire.ApprovalReplies = nil
	t.Cleanup(func() {
		wire.SetFrameWriter(old)
		wire.ApprovalReplies = oldReplies
	})

	got, err := callNested("codemode_probe", json.RawMessage(`{}`), nil)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(got, "supersecretvalue") || !strings.Contains(got, "[REDACTED]") {
		t.Fatalf("scrub: %q", got)
	}
	text := frames.String()
	if !strings.Contains(text, `"type":"codemode_call"`) || strings.Contains(text, `"type":"tool_call"`) {
		t.Fatalf("frames: %s", text)
	}
	if strings.Contains(text, "supersecretvalue") {
		t.Fatalf("event leaked secret: %s", text)
	}

	frames.Reset()
	only := []string{"read"}
	if _, err := callNested("codemode_probe", json.RawMessage(`{}`), &only); err == nil || !strings.Contains(err.Error(), "unknown tool") {
		t.Fatalf("allowlist: %v", err)
	}
	if _, err := callNested("codemode", json.RawMessage(`{"source":"return 1"}`), nil); err == nil || !strings.Contains(err.Error(), "cannot call codemode") {
		t.Fatalf("recursion: %v", err)
	}
	if _, err := callNested("subagent", json.RawMessage(`{"system":"s","task":"t","tools":["read"]}`), nil); err == nil || !strings.Contains(err.Error(), "cannot call subagent") {
		t.Fatalf("subagent: %v", err)
	}
	if _, err := callNested("bash", json.RawMessage(`{"command":"ssh host uptime"}`), nil); err == nil || !strings.Contains(err.Error(), "approval requires yap serve") {
		t.Fatalf("guard: %v", err)
	}
	if strings.Contains(frames.String(), `"type":"tool_call"`) {
		t.Fatalf("nested refusal emitted tool_call: %s", frames.String())
	}
}
