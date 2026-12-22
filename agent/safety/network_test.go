package safety

import (
	"strings"
	"testing"
)

func TestNetworkGuardMatch(t *testing.T) {
	g, err := NewNetworkGuard(NetworkGuardConfig{
		AskDomains: []string{"THUIS.", "internal.example"},
		AskCIDRs:   []string{"10.0.0.7/8", "fd00::/8", "::ffff:192.168.0.0/112"},
	})
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ text, destination string }{
		{"curl https://API.Thuis.:8443/a", "api.thuis"},
		{"ssh user@thuis", "thuis"},
		{"ping api.thuis", "api.thuis"},
		{"echo 'THUIS.'", "thuis"},
		{"https://user:pass@deep.internal.example/path", "deep.internal.example"},
		{"curl http://10.2.3.4:8080/a", "10.2.3.4"},
		{"connect [10.2.3.4]:22", "10.2.3.4"},
		{"connect 10.2.3.4", "10.2.3.4"},
		{"curl 'https://[fd00::1]:443/'", "fd00::1"},
		{"connect fd00::abcd", "fd00::abcd"},
		{"connect [fd00::1%eth0]:22", "fd00::1"},
		{"connect [::ffff:10.2.3.4]:22", "10.2.3.4"},
		{"connect ::ffff:192.168.1.2", "192.168.1.2"},
		{"connect 192.168.1.2:22", "192.168.1.2"},
		{"echo evilthuis thuis.example.com notinternal.example", ""},
		{"curl https://evilthuis:443/", ""},
		{"echo _thuis thuis_ éthuis thuisé -thuis thuis-", ""},
		{"echo x..thuis thuis..", ""},
		{"curl http://110.2.3.4:80", ""},
		{"echo x10.2.3.4 10.2.3.4.example 10.2.3.400", ""},
		{"connect [2001:db8::1]:443", ""},
		{"echo fd00::1.example", ""},
		{"curl https://public.example", ""},
		{"echo $DEST", ""},
		{"", ""},
	} {
		t.Run(tc.text, func(t *testing.T) {
			want := ""
			if tc.destination != "" {
				want = "mentions protected destination " + tc.destination
			}
			if got := g.Match(tc.text); got != want {
				t.Errorf("Match(%q) = %q, want %q", tc.text, got, want)
			}
		})
	}
}

func TestNetworkGuardConfig(t *testing.T) {
	for _, domain := range []string{"", ".", "*.thuis", "https://thuis", "thuis:80", "user@thuis", " thuis", "thuis ", "a..b", "thuis..", "-thuis", "thuis-", "a_b", "thüis", strings.Repeat("a", 64), strings.Repeat("a.", 127) + "ab"} {
		t.Run("invalid domain "+domain, func(t *testing.T) {
			if _, err := NewNetworkGuard(NetworkGuardConfig{AskDomains: []string{domain}}); err == nil {
				t.Fatal("expected error")
			}
		})
	}
	for _, cidr := range []string{"", "10.0.0.1", "10.0.0.0/33", "fd00::/129", "bad/8", " 10.0.0.0/8"} {
		t.Run("invalid CIDR "+cidr, func(t *testing.T) {
			if _, err := NewNetworkGuard(NetworkGuardConfig{AskCIDRs: []string{cidr}}); err == nil {
				t.Fatal("expected error")
			}
		})
	}
	for _, domain := range []string{"localhost", "THUIS.", "a-b.example", strings.Repeat("a", 63)} {
		if _, err := NewNetworkGuard(NetworkGuardConfig{AskDomains: []string{domain}}); err != nil {
			t.Errorf("valid domain %q: %v", domain, err)
		}
	}
}

func TestNetworkGuardEmpty(t *testing.T) {
	empty, err := NewNetworkGuard(NetworkGuardConfig{})
	if err != nil {
		t.Fatal(err)
	}
	for _, g := range []*NetworkGuard{nil, {}, empty} {
		if got := g.Match("https://thuis/ 10.0.0.1 [fd00::1]:80"); got != "" {
			t.Errorf("empty guard matched: %q", got)
		}
	}
}
