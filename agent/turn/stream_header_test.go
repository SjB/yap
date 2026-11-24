package turn

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"

	"boers.email/yap/agent/config"
	"boers.email/yap/agent/document"
	"boers.email/yap/agent/internal/testutil"
	"boers.email/yap/agent/llm"
)

// streamHeaderModel emits tool-call start events (as a streaming provider
// does) before publishing the complete calls in the result, exercising the
// header-open/close path that lets the buffer show a tool name as soon as the
// model commits to the call.
type streamHeaderModel struct {
	// calls is the number of tool calls to request on the first step.
	calls int
	step  int
}

func (m *streamHeaderModel) DoStream(_ context.Context, _ llm.Params) (*llm.Stream, error) {
	events := make(chan llm.Event, 4)
	stream := llm.NewStream(events)
	go func() {
		if m.step == 0 && m.calls > 0 {
			m.step++
			// The start of every call arrives before any arguments, as a
			// provider streaming parallel tool calls does.
			for i := 1; i <= m.calls; i++ {
				events <- llm.Event{
					Type:       llm.EventToolCall,
					ToolCallID: "c" + string(rune('0'+i)),
					ToolName:   "bash",
				}
			}
			var toolCalls []llm.ToolCall
			var parts []llm.Part
			for i := 1; i <= m.calls; i++ {
				id := "c" + string(rune('0'+i))
				in := json.RawMessage(`{"command":"echo ` + string(rune('0'+i)) + `"}`)
				toolCalls = append(toolCalls, llm.ToolCall{ID: id, Name: "bash", Input: in})
				parts = append(parts, llm.Part{Type: llm.PartToolCall, ToolCallID: id, ToolName: "bash", ToolInput: in})
			}
			close(events)
			stream.SetResult(llm.Result{
				ToolCalls:        toolCalls,
				FinishReason:     "tool_calls",
				ResponseMessages: []llm.Message{{Role: llm.RoleAssistant, Content: parts}},
			})
			return
		}
		events <- llm.Event{Type: llm.EventText, Text: "done"}
		close(events)
		stream.SetResult(llm.Result{Text: "done", FinishReason: "stop"})
	}()
	return stream, nil
}

type streamHeaderProvider struct{ model *streamHeaderModel }

func (p streamHeaderProvider) Model(string) llm.LanguageModel { return p.model }

func runStreamedToolSend(t *testing.T, calls int) string {
	t.Helper()
	model := &streamHeaderModel{calls: calls}
	old := providerFactory
	providerFactory = func(string, config.Provider) (llm.Provider, error) { return streamHeaderProvider{model}, nil }
	defer func() { providerFactory = old }()
	// providerFactory is overridden, but resolveModel still requires the
	// provider to exist in config with its key env set.
	testutil.WriteConfig(t, `"mock": {"base_url": "http://127.0.0.1:1/v1", "api_key_env": "YAP_TEST_KEY"}`)
	t.Setenv("YAP_TEST_KEY", "k")
	var out bytes.Buffer
	if err := Run(context.Background(), "mock", "m1", Request{Transcript: "# @user\ngo\n"}, &out, func() Boundary { return Boundary{} }, nil); err != nil {
		t.Fatalf("run: %v", err)
	}
	return out.String()
}

// TestStreamedToolHeaderSingle: a single tool call whose start event arrives
// before the arguments is written as a well-formed multi-line header, and the
// region still flattens into the transcript.
func TestStreamedToolHeaderSingle(t *testing.T) {
	s := runStreamedToolSend(t, 1)
	if !strings.Contains(s, "<!-- yap:tool\n{\"id\":\"c1\",\"name\":\"bash\",\"arguments\":{\"command\":\"echo 1\"}}\n-->\n") {
		t.Fatalf("streamed header not emitted in multi-line form:\n%s", s)
	}
	msgs := document.Messages("# @assistant\n" + s)
	if !strings.Contains(msgs[0].Content, "Tool call: bash") || !strings.Contains(msgs[0].Content, "echo 1") {
		t.Fatalf("flattened transcript lost the call: %+v", msgs)
	}
}

// TestStreamedToolHeaderParallel: a second call's opener must not nest inside
// the first still-open header. The first call streams (open+close); the rest
// fall back to complete headers, and both regions stay well-formed.
func TestStreamedToolHeaderParallel(t *testing.T) {
	s := runStreamedToolSend(t, 2)
	if strings.Count(s, "\n<!-- yap:tool") != 2 {
		t.Fatalf("expected two tool headers:\n%s", s)
	}
	if strings.Count(s, "\n<!-- /yap:tool -->\n") != 2 {
		t.Fatalf("expected two closed tool regions:\n%s", s)
	}
	// The first region must close before the second header opens (no nesting).
	firstClose := strings.Index(s, "<!-- /yap:tool -->")
	secondOpen := strings.Index(s[firstClose+1:], "<!-- yap:tool")
	if secondOpen < 0 {
		t.Fatalf("second header missing:\n%s", s)
	}
	// Both calls flatten into the transcript in order.
	msgs := document.Messages("# @assistant\n" + s)
	if strings.Count(msgs[0].Content, "Tool call: bash") != 2 {
		t.Fatalf("flattened transcript lost a call: %+v", msgs)
	}
}
