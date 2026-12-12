package goai

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"

	"boers.email/yap/agent/llm"
)

func TestChatGPTSessionHeaders(t *testing.T) {
	for _, tc := range []struct {
		name  string
		login bool
		key   string
	}{
		{"subscription", true, "yap:session-a"},
		{"api-key", false, "yap:session-a"},
		{"no-session", true, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				want := ""
				if tc.login {
					want = tc.key
				}
				for _, header := range []string{"session-id", "thread-id", "x-client-request-id"} {
					if got := r.Header.Get(header); got != want {
						t.Errorf("%s = %q, want %q", header, got, want)
					}
				}
				var body map[string]any
				if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
					t.Error(err)
				}
				if tc.key != "" && body["prompt_cache_key"] != tc.key {
					t.Errorf("prompt_cache_key = %v, want %q", body["prompt_cache_key"], tc.key)
				}
				w.Header().Set("Content-Type", "text/event-stream")
				fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"output\":[],\"usage\":{\"input_tokens\":10,\"output_tokens\":0}}}\n\n")
			}))
			defer srv.Close()
			p := &providerImpl{name: "openai", baseURL: srv.URL + "/v1", apiKey: "test"}
			if tc.login {
				p.token = func(context.Context) (string, error) { return "test", nil }
				p.authOptions = map[string]any{"store": false}
			}
			model := p.Model("gpt-6.1-sol")
			for range 2 {
				s, err := model.DoStream(context.Background(), llm.Params{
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
			}
		})
	}
}
