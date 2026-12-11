package goai

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"

	sdk "github.com/zendev-sh/goai"
	"github.com/zendev-sh/goai/provider"

	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/wire"
)

func TestImagePartReachesSDK(t *testing.T) {
	url := "data:image/png;base64,iVBORw0KGgo="
	got := toSDKMessage(llm.Message{Role: llm.RoleUser, Content: []llm.Part{
		{Type: llm.PartText, Text: "Look"},
		{Type: llm.PartImage, URL: url},
	}})
	if len(got.Content) != 2 || got.Content[1].Type != provider.PartImage || got.Content[1].URL != url {
		t.Fatalf("image lost by adapter: %+v", got.Content)
	}
}

// fakeModel is a fake GoAI LanguageModel. It records every GenerateParams it
// receives and returns one fixed ordered response (reasoning with a signature,
// text, then a tool call with a thought signature).
type fakeModel struct {
	id        string
	gotParams []provider.GenerateParams
}

func (f *fakeModel) ModelID() string {
	if f.id != "" {
		return f.id
	}
	return "fake"
}

func (f *fakeModel) DoGenerate(ctx context.Context, params provider.GenerateParams) (*provider.GenerateResult, error) {
	return nil, fmt.Errorf("not used")
}

func (f *fakeModel) DoStream(ctx context.Context, params provider.GenerateParams) (*provider.StreamResult, error) {
	f.gotParams = append(f.gotParams, params)
	out := make(chan provider.StreamChunk, 8)
	go func() {
		out <- provider.StreamChunk{Type: provider.ChunkReasoning, Text: "think", Metadata: map[string]any{"signature": "sig-1"}}
		out <- provider.StreamChunk{Type: provider.ChunkText, Text: "hi "}
		out <- provider.StreamChunk{Type: provider.ChunkToolCall, ToolCallID: "c1", ToolName: "t", ToolInput: "{}", Metadata: map[string]any{"thoughtSignature": "ts-1"}}
		out <- provider.StreamChunk{
			Type: provider.ChunkFinish,
			Content: []provider.Part{
				{Type: provider.PartReasoning, Text: "think", ProviderOptions: map[string]any{"signature": "sig-1"}},
				{Type: provider.PartText, Text: "hi "},
				{Type: provider.PartToolCall, ToolCallID: "c1", ToolName: "t", ToolInput: []byte("{}"), ProviderOptions: map[string]any{"thoughtSignature": "ts-1"}},
			},
			FinishReason: provider.FinishToolCalls,
			Usage:        provider.Usage{InputTokens: 3, OutputTokens: 4},
		}
		close(out)
	}()
	return &provider.StreamResult{Stream: out}, nil
}

// TestDoStreamPreservesOrderedPartsAcrossToolResult proves the adapter keeps
// GoAI's exact ordered assistant parts (and their provider metadata) intact
// from the first response through a Yap tool result into the second request.
func TestDoStreamPreservesOrderedPartsAcrossToolResult(t *testing.T) {
	fake := &fakeModel{}
	m := &modelImpl{model: fake, name: "compat"}
	tools := []llm.Tool{{Name: "t", InputSchema: []byte(`{"type":"object"}`)}}

	// First generation: a user message only.
	msgs := []llm.Message{{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "go"}}}}
	s1, err := m.DoStream(context.Background(), llm.Params{Messages: msgs, Tools: tools})
	if err != nil {
		t.Fatal(err)
	}
	var reasoningText, textText string
	for ev := range s1.Events {
		switch ev.Type {
		case llm.EventReasoning:
			reasoningText += ev.Text
		case llm.EventText:
			textText += ev.Text
		}
	}
	r1 := s1.Result()
	if r1.Err != nil {
		t.Fatal(r1.Err)
	}
	if reasoningText != "think" || textText != "hi " {
		t.Fatalf("streamed text wrong: reasoning=%q text=%q", reasoningText, textText)
	}
	if len(r1.ResponseMessages) != 1 {
		t.Fatalf("expected 1 assistant response message, got %d", len(r1.ResponseMessages))
	}
	parts := r1.ResponseMessages[0].Content
	if len(parts) != 3 || parts[0].Type != llm.PartReasoning || parts[1].Type != llm.PartText || parts[2].Type != llm.PartToolCall {
		t.Fatalf("ordered parts wrong: %+v", parts)
	}
	if parts[0].ProviderOptions["signature"] != "sig-1" {
		t.Fatalf("reasoning signature lost: %+v", parts[0].ProviderOptions)
	}
	if parts[2].ProviderOptions["thoughtSignature"] != "ts-1" {
		t.Fatalf("thought signature lost: %+v", parts[2].ProviderOptions)
	}

	// Second generation: append the exact assistant message + a native
	// tool-result message, as the agent loop does.
	history := append(append([]llm.Message{}, msgs...), r1.ResponseMessages...)
	history = append(history, llm.Message{
		Role:    llm.RoleTool,
		Content: []llm.Part{{Type: llm.PartToolResult, ToolCallID: "c1", ToolName: "t", ToolOutput: "result"}},
	})
	s2, err := m.DoStream(context.Background(), llm.Params{Messages: history, Tools: tools})
	if err != nil {
		t.Fatal(err)
	}
	for range s2.Events {
	}
	if r2 := s2.Result(); r2.Err != nil {
		t.Fatal(r2.Err)
	}

	// The fake saw the exact parts unchanged on the second generation.
	if len(fake.gotParams) != 2 {
		t.Fatalf("expected 2 generation calls, got %d", len(fake.gotParams))
	}
	got := fake.gotParams[1].Messages
	if len(got) != 3 {
		t.Fatalf("expected [user, assistant, tool] on second generation, got %d messages", len(got))
	}
	asst := got[1]
	if asst.Role != provider.RoleAssistant || len(asst.Content) != 3 {
		t.Fatalf("assistant message wrong: %+v", asst)
	}
	if asst.Content[0].Type != provider.PartReasoning || asst.Content[0].ProviderOptions["signature"] != "sig-1" {
		t.Fatalf("reasoning part/options not preserved: %+v", asst.Content[0])
	}
	if asst.Content[1].Type != provider.PartText || asst.Content[1].Text != "hi " {
		t.Fatalf("text part not preserved: %+v", asst.Content[1])
	}
	if asst.Content[2].Type != provider.PartToolCall || asst.Content[2].ProviderOptions["thoughtSignature"] != "ts-1" {
		t.Fatalf("tool-call part/options not preserved: %+v", asst.Content[2])
	}
	tool := got[2]
	if tool.Role != provider.RoleTool || len(tool.Content) != 1 || tool.Content[0].ToolCallID != "c1" || tool.Content[0].ToolOutput != "result" {
		t.Fatalf("tool result message wrong: %+v", tool)
	}
}

// TestDoStreamOpenAIKeepsReasoningInHistory: OpenAI's stateless Responses
// route requires reasoning items (encrypted_content) to be replayed so the
// model does not re-reason from scratch on every turn. The adapter preserves
// them for OpenAI exactly as it does for every other provider.
func TestDoStreamOpenAIKeepsReasoningInHistory(t *testing.T) {
	fake := &fakeModel{}
	m := &modelImpl{model: fake, name: "openai"}

	history := []llm.Message{
		{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "go"}}},
		{Role: llm.RoleAssistant, Content: []llm.Part{
			{Type: llm.PartReasoning, Text: "think", ProviderOptions: map[string]any{"encryptedContent": "opaque"}},
			{Type: llm.PartText, Text: "answer"},
			{Type: llm.PartToolCall, ToolCallID: "c1", ToolName: "t", ToolInput: json.RawMessage(`{}`)},
		}},
	}
	s, err := m.DoStream(context.Background(), llm.Params{Messages: history, Tools: []llm.Tool{{Name: "t"}}})
	if err != nil {
		t.Fatal(err)
	}
	for range s.Events {
	}
	if r := s.Result(); r.Err != nil {
		t.Fatal(r.Err)
	}
	if len(fake.gotParams) != 1 {
		t.Fatalf("expected 1 call, got %d", len(fake.gotParams))
	}
	asst := fake.gotParams[0].Messages[1]
	if asst.Role != provider.RoleAssistant {
		t.Fatalf("assistant role = %v", asst.Role)
	}
	if len(asst.Content) != 3 {
		t.Fatalf("assistant parts = %d, want 3 (reasoning kept): %+v", len(asst.Content), asst.Content)
	}
	if asst.Content[0].Type != provider.PartReasoning || asst.Content[0].ProviderOptions["encryptedContent"] != "opaque" {
		t.Fatalf("reasoning part lost: %+v", asst.Content[0])
	}
	if asst.Content[1].Type != provider.PartText || asst.Content[1].Text != "answer" {
		t.Fatalf("text part wrong: %+v", asst.Content[1])
	}
	if asst.Content[2].Type != provider.PartToolCall || asst.Content[2].ToolCallID != "c1" {
		t.Fatalf("tool-call part wrong: %+v", asst.Content[2])
	}
}

// TestRouteMessages pins where each provider's system prompt goes. OpenAI keeps
// it in the message array (the Responses API prompt-caches input but bills
// top-level instructions uncached); every other provider gets it as the
// top-level system field.
func TestRouteMessages(t *testing.T) {
	msgs := []llm.Message{
		{Role: llm.RoleSystem, Content: []llm.Part{{Type: llm.PartText, Text: "sys"}}},
		{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "hi"}}},
	}

	system, rest := routeMessages("openai", msgs)
	if len(system) != 0 {
		t.Fatalf("openai must not extract system to top-level: %q", system)
	}
	if len(rest) != 2 || rest[0].Role != provider.RoleSystem || rest[1].Role != provider.RoleUser {
		t.Fatalf("openai rest wrong: %+v", rest)
	}

	system, rest = routeMessages("anthropic", msgs)
	if len(system) != 1 || system[0] != "sys" {
		t.Fatalf("anthropic system = %q, want [sys]", system)
	}
	if len(rest) != 1 || rest[0].Role != provider.RoleUser {
		t.Fatalf("anthropic rest wrong: %+v", rest)
	}
}

// TestDoStreamOpenAIPromptCacheKey: OpenAI requests carry a stable
// prompt_cache_key (a routing hint that keeps one conversation's steps on the
// same cache machine); other providers must not receive it.
func TestDoStreamOpenAIPromptCacheKey(t *testing.T) {
	fake := &fakeModel{}
	m := &modelImpl{model: fake, name: "openai", authOptions: map[string]any{"store": false}}
	msgs := []llm.Message{{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "go"}}}}

	s, err := m.DoStream(context.Background(), llm.Params{Messages: msgs, PromptCacheKey: "yap:abc"})
	if err != nil {
		t.Fatal(err)
	}
	for range s.Events {
	}
	if got := fake.gotParams[0].ProviderOptions["prompt_cache_key"]; got != "yap:abc" {
		t.Fatalf("prompt_cache_key = %v, want yap:abc", got)
	}

	// A non-OpenAI provider must not get the key (it would be passed through as
	// an unknown parameter and some providers reject those).
	fake2 := &fakeModel{}
	m2 := &modelImpl{model: fake2, name: "deepseek"}
	if _, err := m2.DoStream(context.Background(), llm.Params{Messages: msgs, PromptCacheKey: "yap:abc"}); err != nil {
		t.Fatal(err)
	}
	if got := fake2.gotParams[0].ProviderOptions["prompt_cache_key"]; got != nil {
		t.Fatalf("deepseek must not receive prompt_cache_key, got %v", got)
	}
}

// TestToLLMUsage pins the provider-specific normalization: Google folds
// thinking into completion, OpenAI keeps output_tokens as-is (reasoning
// already included), and Anthropic's cache-creation tokens survive.
func TestToLLMUsage(t *testing.T) {
	g := toLLMUsage("google", provider.Usage{InputTokens: 100, OutputTokens: 20, ReasoningTokens: 30, CacheReadTokens: 40})
	if g.CompletionTokens != 50 || g.CacheReadTokens != 40 || g.CacheWriteTokens != 0 {
		t.Fatalf("google usage: %+v", g)
	}

	o := toLLMUsage("openai", provider.Usage{InputTokens: 100, OutputTokens: 50, ReasoningTokens: 30, CacheReadTokens: 10})
	if o.CompletionTokens != 50 || o.CacheReadTokens != 10 {
		t.Fatalf("openai usage: %+v", o)
	}

	a := toLLMUsage("anthropic", provider.Usage{InputTokens: 10, OutputTokens: 5, CacheReadTokens: 100, CacheWriteTokens: 50})
	if a.CompletionTokens != 5 || a.CacheReadTokens != 100 || a.CacheWriteTokens != 50 {
		t.Fatalf("anthropic usage: %+v", a)
	}
}

// TestClassify pins the wire-error taxonomy: auth vs rate-limit vs network
// vs context-overflow vs internal, so the frontend can branch on a code
// instead of string-matching.
func TestClassify(t *testing.T) {
	cases := []struct {
		name string
		err  error
		code int
	}{
		{"auth", &sdk.APIError{StatusCode: 401, Message: "unauthorized"}, wire.CodeAuth},
		{"forbidden", &sdk.APIError{StatusCode: 403, Message: "forbidden"}, wire.CodeAuth},
		{"rate limited", &sdk.APIError{StatusCode: 429, IsRetryable: true}, wire.CodeRateLimited},
		{"server 500", &sdk.APIError{StatusCode: 500, IsRetryable: true}, wire.CodeProviderServer},
		{"bad request", &sdk.APIError{StatusCode: 400}, wire.CodeInternal},
		{"overflow", &sdk.ContextOverflowError{Message: "context overflow"}, wire.CodeContextOverflow},
		{"network", &net.OpError{Op: "dial", Err: errors.New("connection refused")}, wire.CodeNetwork},
		{"unknown", errors.New("something else"), wire.CodeInternal},
	}
	for _, c := range cases {
		if code, _ := Classify(c.err); code != c.code {
			t.Errorf("%s: code = %d, want %d", c.name, code, c.code)
		}
	}

	// An auth APIError carries its status code as machine-readable data.
	code, data := Classify(&sdk.APIError{StatusCode: 401, Message: "unauthorized"})
	if code != wire.CodeAuth || data["status"] != 401 {
		t.Fatalf("auth data wrong: code=%d data=%v", code, data)
	}
}

func TestTransient(t *testing.T) {
	cases := []struct {
		name string
		err  error
		want bool
	}{
		{"nil", nil, false},
		{"retryable 503", &sdk.APIError{StatusCode: http.StatusServiceUnavailable, IsRetryable: true}, true},
		{"retryable 500", &sdk.APIError{StatusCode: http.StatusInternalServerError, IsRetryable: true}, true},
		{"non-retryable 503", &sdk.APIError{StatusCode: http.StatusServiceUnavailable, IsRetryable: false}, false},
		{"rate limit", &sdk.APIError{StatusCode: http.StatusTooManyRequests, IsRetryable: true}, true},
		{
			"out of credit",
			&sdk.APIError{StatusCode: http.StatusTooManyRequests, IsRetryable: true, ResponseBody: `{"error":{"code":"insufficient_quota"}}`},
			false,
		},
		{"network refused", &net.OpError{Op: "dial", Err: errors.New("connection refused")}, true},
		{"context canceled", context.Canceled, false},
		{"context deadline", context.DeadlineExceeded, false},
		{"plain error", errors.New("boom"), false},
	}
	for _, c := range cases {
		if got := transient(c.err); got != c.want {
			t.Errorf("%s: transient()=%v, want %v", c.name, got, c.want)
		}
	}
}

// retryHeaders keeps a retry test instant without stubbing the backoff: the SDK
// honours retry-after-ms verbatim, so the test walks the real header path.
var retryHeaders = map[string]string{"retry-after-ms": "5"}

func unavailable() error {
	return &sdk.APIError{
		StatusCode:      http.StatusServiceUnavailable,
		IsRetryable:     true,
		Message:         "upstream unavailable",
		ResponseHeaders: retryHeaders,
	}
}

func quotaExceeded() error {
	return &sdk.APIError{
		StatusCode:      http.StatusTooManyRequests,
		IsRetryable:     true,
		Message:         "You exceeded your current quota, please check your plan and billing details.",
		ResponseBody:    `{"error":{"message":"You exceeded your current quota","type":"insufficient_quota","code":"insufficient_quota"}}`,
		ResponseHeaders: retryHeaders,
	}
}

// scriptedModel fails with the scripted errors, then streams "done".
type scriptedModel struct {
	calls  int
	errs   []error
	onCall func(int)
}

func (m *scriptedModel) ModelID() string { return "fake" }

func (m *scriptedModel) DoGenerate(context.Context, provider.GenerateParams) (*provider.GenerateResult, error) {
	return nil, errors.New("not used")
}

func (m *scriptedModel) DoStream(_ context.Context, _ provider.GenerateParams) (*provider.StreamResult, error) {
	m.calls++
	if m.onCall != nil {
		m.onCall(m.calls)
	}
	if m.calls <= len(m.errs) {
		return nil, m.errs[m.calls-1]
	}
	ch := make(chan provider.StreamChunk, 2)
	ch <- provider.StreamChunk{Type: provider.ChunkText, Text: "done"}
	ch <- provider.StreamChunk{Type: provider.ChunkFinish, FinishReason: provider.FinishStop}
	close(ch)
	return &provider.StreamResult{Stream: ch}, nil
}

// captureFrames records every wire frame emitted during the test, so retry
// events can be counted and inspected.
func captureFrames(t *testing.T) func() string {
	t.Helper()
	var journal strings.Builder
	old := wire.SetFrameWriter(writerFunc(func(p []byte) (int, error) {
		journal.Write(p)
		return len(p), nil
	}))
	t.Cleanup(func() { wire.SetFrameWriter(old) })
	return journal.String
}

type writerFunc func([]byte) (int, error)

func (f writerFunc) Write(p []byte) (int, error) { return f(p) }

func stepParams() llm.Params {
	return llm.Params{Messages: []llm.Message{{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "go"}}}}}
}

// TestDoStreamRetriesTransientErrors: a transient failure before any chunk is
// consumed is retried by the adapter, with one event per retry, and the turn
// proceeds on the later attempt.
func TestDoStreamRetriesTransientErrors(t *testing.T) {
	old := retryAttempts
	retryAttempts = 2
	t.Cleanup(func() { retryAttempts = old })

	fake := &scriptedModel{errs: []error{unavailable(), unavailable()}}
	m := &modelImpl{model: failFastModel{fake}, name: "compat"}
	frame := captureFrames(t)

	stream, err := m.DoStream(context.Background(), stepParams())
	if err != nil {
		t.Fatalf("DoStream: %v", err)
	}
	var text string
	for ev := range stream.Events {
		text += ev.Text
	}
	if res := stream.Result(); res.Err != nil {
		t.Fatalf("stream result: %v", res.Err)
	}
	if text != "done" {
		t.Fatalf("text = %q, want %q", text, "done")
	}
	if fake.calls != 3 {
		t.Fatalf("upstream calls = %d, want 3 (initial + 2 retries)", fake.calls)
	}
	var retries []map[string]any
	for _, line := range strings.Split(frame(), "\n") {
		if !strings.Contains(line, `"type":"retry"`) {
			continue
		}
		var record struct {
			Event map[string]any `json:"event"`
		}
		if err := json.Unmarshal([]byte(line), &record); err != nil {
			t.Fatalf("retry event is not JSON: %v (%s)", err, line)
		}
		retries = append(retries, record.Event)
	}
	if len(retries) != 2 {
		t.Fatalf("retry events = %d, want 2: %s", len(retries), frame())
	}
	if got := retries[0]["attempt"]; got != float64(1) {
		t.Errorf("first attempt number = %v, want 1", got)
	}
	if got := retries[1]["attempt"]; got != float64(2) {
		t.Errorf("second attempt number = %v, want 2", got)
	}
	if got := retries[0]["delay_ms"]; got != float64(5) {
		t.Errorf("delay_ms = %v, want the retry-after-ms header (5)", got)
	}
}

// TestDoStreamRetryBudget: the attempt count is bounded, and the last error is
// the one that surfaces.
func TestDoStreamRetryBudget(t *testing.T) {
	old := retryAttempts
	retryAttempts = 1
	t.Cleanup(func() { retryAttempts = old })

	fake := &scriptedModel{errs: []error{unavailable(), unavailable()}}
	m := &modelImpl{model: failFastModel{fake}, name: "compat"}
	frame := captureFrames(t)

	if _, err := m.DoStream(context.Background(), stepParams()); err == nil {
		t.Fatal("DoStream returned nil error with the budget exhausted")
	}
	if fake.calls != 2 {
		t.Fatalf("upstream calls = %d, want 2 (initial + 1 retry)", fake.calls)
	}
	if got := strings.Count(frame(), `"type":"retry"`); got != 1 {
		t.Fatalf("retry events = %d, want 1", got)
	}
}

// TestDoStreamOutOfCreditFailsFast: a 429 that means exhausted quota must not
// burn the retry budget — no waiting fixes a billing problem.
func TestDoStreamOutOfCreditFailsFast(t *testing.T) {
	old := retryAttempts
	retryAttempts = 3
	t.Cleanup(func() { retryAttempts = old })

	fake := &scriptedModel{errs: []error{quotaExceeded()}}
	m := &modelImpl{model: failFastModel{fake}, name: "compat"}
	frame := captureFrames(t)

	_, err := m.DoStream(context.Background(), stepParams())
	if err == nil {
		t.Fatal("DoStream returned nil error for an out-of-credit 429")
	}
	if fake.calls != 1 {
		t.Fatalf("upstream calls = %d, want 1 (no retry)", fake.calls)
	}
	if strings.Contains(frame(), `"type":"retry"`) {
		t.Fatalf("unexpected retry event: %s", frame())
	}
	if code, _ := Classify(err); code != wire.CodeOutOfCredit {
		t.Fatalf("Classify = %d, want CodeOutOfCredit", code)
	}
}

// TestDoStreamRetryStopsOnCancel: cancelling during the backoff aborts promptly
// and does not issue another upstream request.
func TestDoStreamRetryStopsOnCancel(t *testing.T) {
	old := retryAttempts
	retryAttempts = 3
	t.Cleanup(func() { retryAttempts = old })

	firstCall := make(chan struct{}, 1)
	slow := &sdk.APIError{
		StatusCode:      http.StatusServiceUnavailable,
		IsRetryable:     true,
		Message:         "unavailable",
		ResponseHeaders: map[string]string{"retry-after": "30"},
	}
	fake := &scriptedModel{
		errs: []error{slow},
		onCall: func(call int) {
			if call == 1 {
				firstCall <- struct{}{}
			}
		},
	}
	m := &modelImpl{model: failFastModel{fake}, name: "compat"}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := m.DoStream(ctx, stepParams())
		done <- err
	}()
	<-firstCall
	cancel()

	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("DoStream error = %v, want context canceled", err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("cancel during backoff did not abort promptly")
	}
	if fake.calls != 1 {
		t.Fatalf("upstream calls = %d, want 1 after cancellation", fake.calls)
	}
}
