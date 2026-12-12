package goai

import (
	"testing"
)

func TestCacheOptionsDoNotMutateConfig(t *testing.T) {
	for _, tc := range []struct {
		name          string
		auth, options map[string]any
	}{
		{"auth-only", map[string]any{"store": false}, nil},
		{"options-only", nil, map[string]any{"reasoning_effort": "medium"}},
		{"merged", map[string]any{"store": false}, map[string]any{"reasoning_effort": "medium"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := &modelImpl{name: "openai", chatgpt: true, authOptions: tc.auth, options: tc.options}
			m.cacheOptions("session-a")
			m.cacheOptions("session-b")
			m.cacheOptions("")
			for _, config := range []map[string]any{tc.auth, tc.options} {
				if _, ok := config["prompt_cache_key"]; ok {
					t.Fatal("session key leaked into shared provider configuration")
				}
			}
		})
	}
}
