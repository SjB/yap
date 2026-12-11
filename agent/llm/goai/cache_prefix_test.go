package goai

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"

	"testing"

	sdk "github.com/zendev-sh/goai"
	"github.com/zendev-sh/goai/provider"
	"github.com/zendev-sh/goai/provider/openai"
)

// captureServer records every request body and returns a minimal SSE stream so
// the stream machinery drains without erroring.
func captureServer(t *testing.T, bodies *[]map[string]any) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		var body map[string]any
		if json.Unmarshal(raw, &body) == nil {
			*bodies = append(*bodies, body)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = io.WriteString(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_test\",\"object\":\"response\",\"status\":\"completed\",\"output\":[],\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"total_tokens\":2}}}\n\n")
	}))
	t.Cleanup(srv.Close)
	return srv
}

func transcript() []provider.Message {
	return []provider.Message{
		sdk.UserMessage("hello"),
		sdk.AssistantMessage("hi there"),
		sdk.UserMessage("do a task"),
	}
}

// TestResponsesInputIsPrefixStable asserts the core cache invariant: the
// request body for [base] must be a byte-for-byte prefix of the request body
// for [base + new messages]. If the Responses input serialization is
// non-deterministic, OpenAI cannot cache the transcript and re-bills it
// uncached every step.
func TestResponsesInputIsPrefixStable(t *testing.T) {
	var bodies []map[string]any
	srv := captureServer(t, &bodies)
	m := openai.Chat("gpt-6.1-sol", openai.WithAPIKey("test"), openai.WithBaseURL(srv.URL))

	step1 := transcript()
	step2 := append(append([]provider.Message(nil), transcript()...),
		provider.Message{Role: provider.RoleAssistant, Content: []provider.Part{
			{Type: provider.PartToolCall, ToolCallID: "call_1", ToolName: "bash", ToolInput: json.RawMessage(`{"command":"ls"}`)},
		}},
		sdk.ToolMessage("call_1", "bash", "file.txt"),
	)

	for i, msgs := range [][]provider.Message{step1, step2} {
		stream, err := sdk.StreamText(context.Background(), m, sdk.WithMessages(msgs...), sdk.WithMaxSteps(1))
		if err != nil {
			t.Fatalf("step %d StreamText: %v", i+1, err)
		}
		for range stream.Stream() {
		}
		_ = stream.Result()
	}
	if len(bodies) != 2 {
		t.Fatalf("expected 2 requests, got %d", len(bodies))
	}

	in1 := inputItems(t, bodies[0])
	in2 := inputItems(t, bodies[1])
	if len(in2) < len(in1) {
		t.Fatalf("step 2 input (%d items) shorter than step 1 (%d items)", len(in2), len(in1))
	}
	for i := range in1 {
		a, _ := json.Marshal(in1[i])
		b, _ := json.Marshal(in2[i])
		if string(a) != string(b) {
			t.Fatalf("input item %d differs between steps:\nstep1: %s\nstep2: %s", i, a, b)
		}
	}
}

func inputItems(t *testing.T, body map[string]any) []map[string]any {
	t.Helper()
	input, ok := body["input"]
	if !ok {
		t.Fatalf("no input field in body: %v", body)
	}
	raw, ok := input.([]any)
	if !ok {
		t.Fatalf("input is %T, want []any", input)
	}
	items := make([]map[string]any, len(raw))
	for i, v := range raw {
		items[i], _ = v.(map[string]any)
	}
	return items
}
