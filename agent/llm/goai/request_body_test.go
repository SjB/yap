package goai

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"sync"
	"testing"

	"github.com/zendev-sh/goai/provider/openai"

	"boers.email/yap/agent/llm"
)

// TestResponsesRequestBodyPrefixStable captures the exact request bodies the
// fork sends for two consecutive agent steps and asserts the real prompt-cache
// invariant: the `input` array of step N+1 is an element-wise prefix extension
// of step N's, and every other field (model, tools, reasoning, store, stream,
// include) is identical. A naive byte-prefix check on the whole JSON is wrong —
// the input array's closing bracket necessarily differs once an item is
// appended — so we compare the parsed fields instead. Any mutation of the
// stable prefix or a cache-affecting setting shows up here, which is what the
// audit's cache_read flapping points at.
func TestResponsesRequestBodyPrefixStable(t *testing.T) {
	var mu sync.Mutex
	var bodies [][]byte

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, err := io.ReadAll(r.Body)
		if err != nil {
			t.Errorf("read body: %v", err)
		}
		mu.Lock()
		bodies = append(bodies, b)
		mu.Unlock()

		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":5,\"total_tokens\":15,\"input_tokens_details\":{\"cached_tokens\":0},\"output_tokens_details\":{\"reasoning_tokens\":0}}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
		w.(http.Flusher).Flush()
	}))
	defer srv.Close()

	forkModel := openai.Chat("gpt-6.1-sol", openai.WithBaseURL(srv.URL+"/v1"), openai.WithAPIKey("test"))
	m := &modelImpl{
		model:       forkModel,
		name:        "openai",
		authOptions: map[string]any{"store": false},
		options:     map[string]any{"reasoning_effort": "medium"},
	}

	tools := []llm.Tool{{Name: "bash", InputSchema: []byte(`{"type":"object"}`)}}

	// Step N: system + user + assistant (reasoning + text + tool call) + tool result.
	stepN := []llm.Message{
		{Role: llm.RoleSystem, Content: []llm.Part{{Type: llm.PartText, Text: "You are helpful."}}},
		{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "do a task"}}},
		{Role: llm.RoleAssistant, Content: []llm.Part{
			{Type: llm.PartReasoning, Text: "summary of thought", ProviderOptions: map[string]any{"openai": map[string]any{"itemId": "rs_1", "encryptedContent": "AAAA"}}},
			{Type: llm.PartText, Text: "I'll do it", ProviderOptions: map[string]any{"itemId": "msg_1"}},
			{Type: llm.PartToolCall, ToolCallID: "call_1", ToolName: "bash", ToolInput: []byte(`{"command":"ls"}`)},
		}},
		{Role: llm.RoleTool, Content: []llm.Part{{Type: llm.PartToolResult, ToolCallID: "call_1", ToolName: "bash", ToolOutput: "file.txt"}}},
	}

	// Step N+1: same history plus one more assistant text message.
	stepN1 := append(append([]llm.Message{}, stepN...), llm.Message{
		Role:    llm.RoleAssistant,
		Content: []llm.Part{{Type: llm.PartText, Text: "done", ProviderOptions: map[string]any{"itemId": "msg_2"}}},
	})

	run := func(msgs []llm.Message) {
		s, err := m.DoStream(context.Background(), llm.Params{Messages: msgs, Tools: tools})
		if err != nil {
			t.Fatalf("DoStream: %v", err)
		}
		for range s.Events {
		}
		if r := s.Result(); r.Err != nil {
			t.Fatalf("stream result: %v", r.Err)
		}
	}

	run(stepN)
	run(stepN1)

	mu.Lock()
	defer mu.Unlock()
	if len(bodies) != 2 {
		t.Fatalf("expected 2 request bodies, got %d", len(bodies))
	}

	var a, b map[string]any
	if err := json.Unmarshal(bodies[0], &a); err != nil {
		t.Fatalf("parse stepN body: %v", err)
	}
	if err := json.Unmarshal(bodies[1], &b); err != nil {
		t.Fatalf("parse stepN+1 body: %v", err)
	}

	// Every field except `input` must be byte-for-byte equal: a change to any
	// cache-affecting setting (model, tools, reasoning, store, include, ...)
	// invalidates the cached prefix.
	for _, key := range []string{"model", "tools", "reasoning", "store", "stream", "include", "instructions", "max_output_tokens", "temperature", "top_p", "text", "prompt_cache_key", "prompt_cache_options"} {
		if !reflect.DeepEqual(a[key], b[key]) {
			t.Errorf("%s changed across steps: stepN=%v stepN+1=%v", key, a[key], b[key])
		}
	}

	// The input array must be a prefix extension, element by element.
	inA, okA := a["input"].([]any)
	inB, okB := b["input"].([]any)
	if !okA || !okB {
		t.Fatalf("input not an array: a=%T b=%T", a["input"], b["input"])
	}
	if len(inB) < len(inA) {
		t.Fatalf("step N+1 input shortened: %d -> %d", len(inA), len(inB))
	}
	for i := range inA {
		if !reflect.DeepEqual(inA[i], inB[i]) {
			t.Errorf("input item %d changed: stepN=%v stepN+1=%v", i, inA[i], inB[i])
		}
	}
	if len(inB) != len(inA)+1 {
		t.Errorf("input grew by %d items, want 1", len(inB)-len(inA))
	}
}
