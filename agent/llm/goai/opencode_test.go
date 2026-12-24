package goai

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"boers.email/yap/agent/llm"
)

func TestOpenCodeGoSessionHeaders(t *testing.T) {
	headers := make(chan http.Header, 5)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/openai/v1/chat/completions" {
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
		}
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		if _, ok := body["prompt_cache_key"]; ok {
			t.Error("OpenCode session ID must not change the request body")
		}
		headers <- r.Header.Clone()
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n")
	}))
	defer srv.Close()

	openCode, err := NewProvider(llm.ProviderConfig{Name: "opencode-go", BaseURL: srv.URL + "/openai/v1"})
	if err != nil {
		t.Fatal(err)
	}
	other, err := NewProvider(llm.ProviderConfig{Name: "other", BaseURL: srv.URL + "/openai/v1"})
	if err != nil {
		t.Fatal(err)
	}
	model := openCode.Model("test-model")
	var firstOneShot string
	for _, tc := range []struct {
		model llm.LanguageModel
		key   string
	}{
		{model, "yap:session-a"},
		{model, "yap:session-a"},
		{model, ""},
		{model, ""},
		{other.Model("test-model"), "yap:session-a"},
	} {
		s, err := tc.model.DoStream(t.Context(), llm.Params{
			Messages:       []llm.Message{{Role: llm.RoleUser, Content: []llm.Part{{Type: llm.PartText, Text: "hello"}}}},
			PromptCacheKey: tc.key,
		})
		if err != nil {
			t.Fatal(err)
		}
		for range s.Events {
		}
		if err := s.Result().Err; err != nil {
			t.Fatal(err)
		}
		h := <-headers
		got := h.Get("x-opencode-session")
		if tc.model != model {
			if got != "" || h.Get("User-Agent") == "yap" {
				t.Errorf("OpenCode headers leaked to another provider: %v", h)
			}
			continue
		}
		if ua := h.Get("User-Agent"); ua != "yap" {
			t.Errorf("User-Agent = %q, want yap", ua)
		}
		if tc.key != "" {
			if got != tc.key {
				t.Errorf("x-opencode-session = %q, want %q", got, tc.key)
			}
			continue
		}
		if !strings.HasPrefix(got, "yap:") || got == "yap:" || got == firstOneShot {
			t.Errorf("expected a fresh one-shot session ID, got %q", got)
		}
		firstOneShot = got
	}
}
