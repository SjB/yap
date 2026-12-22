package tools

import (
	"encoding/json"
	"strings"
	"testing"

	"boers.email/yap/agent/safety"
)

func TestNetworkMentionGuard(t *testing.T) {
	g, err := safety.NewNetworkGuard(safety.NetworkGuardConfig{AskDomains: []string{"thuis"}, AskCIDRs: []string{"10.10.0.0/16"}})
	if err != nil {
		t.Fatal(err)
	}
	SetNetworkGuard(g)
	t.Cleanup(func() { SetNetworkGuard(nil) })
	for _, tt := range []struct {
		name, input string
		want        bool
	}{
		{"bash", `{"command":"curl https://monitoring.thuis"}`, true},
		{"fetch", `{"url":"https://monitoring.thuis"}`, true},
		{"fetch", `{"url":"http://10.10.1.20"}`, true},
		{"mcp_browser_navigate", `{"options":{"urls":["https://monitoring.thuis"]}}`, true},
		{"mcp_browser_navigate", `{"url":"https://monitoring\u002ethuis"}`, true},
		{"mcp_search", `{"query":"search monitoring.thuis"}`, true},
		{"mcp_search", `{"monitoring.thuis":"public"}`, false},
		{"mcp_search", `{broken`, false},
		{"bash", `{"command":"./test.sh"}`, false},
		{"bash", `{"command":"echo public","cwd":"/tmp/monitoring.thuis"}`, false},
		{"fetch", `{"url":"https://monitoring.thuis.example.com"}`, false},
		{"fetch", `{"url":"https://public.example/monitoring.thuis"}`, false},
		{"read", `{"file_path":"monitoring.thuis"}`, false},
	} {
		t.Run(tt.name+tt.input, func(t *testing.T) {
			got := Match(tt.name, json.RawMessage(tt.input))
			if strings.HasPrefix(got, "mentions protected destination ") != tt.want {
				t.Fatalf("got %q, want match %v", got, tt.want)
			}
		})
	}
	if got := Match("bash", json.RawMessage(`{"command":"ssh monitoring.thuis"}`)); got != "remote shell or file transfer" {
		t.Fatalf("existing guard precedence lost: %q", got)
	}
	SetNetworkGuard(nil)
	if got := Match("fetch", json.RawMessage(`{"url":"https://monitoring.thuis"}`)); got != "" {
		t.Fatalf("disabled guard matched: %q", got)
	}
}
