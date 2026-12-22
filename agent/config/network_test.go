package config

import (
	"strings"
	"testing"
)

func TestLoadNetworkGuard(t *testing.T) {
	path := configHome(t)
	for _, tt := range []struct {
		network string
		valid   bool
	}{
		{`{}`, true},
		{`{"ask_domains":["thuis"],"ask_cidrs":["10.10.0.0/16"]}`, true},
		{`{"ask_domains":["*.thuis"]}`, false},
		{`{"ask_cidrs":["10.10"]}`, false},
	} {
		writeSettings(t, path, `{"providers":{"local":{}},"guard":{"network":`+tt.network+`}}`)
		cfg, err := LoadConfig()
		if tt.valid {
			if err != nil {
				t.Fatal(err)
			}
			if cfg.NetworkGuard == nil {
				t.Fatal("guard not compiled")
			}
		} else if err == nil || !strings.Contains(err.Error(), "guard.network") {
			t.Fatalf("expected guard.network error, got %v", err)
		}
	}
}
