package mcp

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"boers.email/yap/agent/utils"
)

func TestSessionConfigPlaywright(t *testing.T) {
	cache := t.TempDir()
	original := ServerConfig{Command: "npx", Args: []string{"-y", "@playwright/mcp@latest", "--headless"}}
	before := append([]string(nil), original.Args...)
	cfg, err := sessionConfig("browser", original, cache)
	if err != nil {
		t.Fatal(err)
	}
	if !filepath.IsAbs(cfg.outputDir) || !strings.HasPrefix(cfg.outputDir, cache+string(os.PathSeparator)) {
		t.Fatalf("output directory is not session-owned and absolute: %q", cfg.outputDir)
	}
	for _, dir := range []string{cfg.outputDir, cfg.tmpDir} {
		if info, err := os.Stat(dir); err != nil || !info.IsDir() {
			t.Fatalf("directory %q: %v", dir, err)
		}
	}
	if !reflect.DeepEqual(original.Args, before) {
		t.Fatal("mutated user config")
	}
	if got := cfg.Args[len(cfg.Args)-4:]; !reflect.DeepEqual(got, []string{"--output-dir", cfg.outputDir, "--file-paths", "absolute"}) {
		t.Fatal(got)
	}
	same, err := sessionConfig("browser", original, cache)
	if err != nil || !configEqual(cfg, same) {
		t.Fatalf("unstable runtime config: %v", err)
	}
	other, err := sessionConfig("other", original, cache)
	if err != nil || other.outputDir == cfg.outputDir {
		t.Fatalf("servers share output: %v", err)
	}
	a, _ := sessionConfig("a/b", original, cache)
	b, _ := sessionConfig("a_b", original, cache)
	if a.tmpDir == b.tmpDir {
		t.Fatal("sanitized server names share storage")
	}
}

func TestSessionConfigBoundaries(t *testing.T) {
	cache := t.TempDir()
	cases := []struct {
		name       string
		cfg        ServerConfig
		cache      string
		wantOutput bool
		wantTemp   bool
	}{
		{"executable", ServerConfig{Command: "/bin/playwright-mcp"}, cache, true, true},
		{"pnpm", ServerConfig{Command: "pnpm", Args: []string{"dlx", "@playwright/mcp"}}, cache, true, true},
		{"custom-name-not-detection", ServerConfig{Command: "other"}, cache, false, true},
		{"wrapper", ServerConfig{Command: "wrapper", Args: []string{"@playwright/mcp"}}, cache, false, true},
		{"shared", ServerConfig{URL: "https://browser.invalid/mcp"}, cache, false, false},
		{"explicit-http", ServerConfig{Transport: "http", Command: "playwright-mcp", URL: "http://localhost/mcp"}, cache, false, false},
		{"one-shot", ServerConfig{Command: "playwright-mcp"}, "", false, false},
		{"explicit-output", ServerConfig{Command: "playwright-mcp", Args: []string{"--output-dir", "/custom"}}, cache, false, true},
		{"explicit-env-output", ServerConfig{Command: "playwright-mcp", Env: map[string]string{"PLAYWRIGHT_MCP_OUTPUT_DIR": "USER_OUTPUT"}}, cache, false, true},
		{"explicit-output-equals", ServerConfig{Command: "playwright-mcp", Args: []string{"--output-dir=/custom"}}, cache, false, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := sessionConfig("playwright", tc.cfg, tc.cache)
			if err != nil {
				t.Fatal(err)
			}
			if (got.outputDir != "") != tc.wantOutput || (got.tmpDir != "") != tc.wantTemp {
				t.Fatalf("runtime config: %+v", got)
			}
			if !tc.wantOutput && hasFlag(got.Args, "--output-dir") != hasFlag(tc.cfg.Args, "--output-dir") {
				t.Fatal("changed unsupported/explicit output args")
			}
		})
	}
}

func TestPlaywrightExplicitFilePaths(t *testing.T) {
	cache := t.TempDir()
	for _, cfg := range []ServerConfig{
		{Command: "playwright-mcp", Args: []string{"--file-paths", "relative"}},
		{Command: "playwright-mcp", Args: []string{"--file-paths=relative"}},
		{Command: "playwright-mcp", Env: map[string]string{"PLAYWRIGHT_MCP_FILE_PATHS": "USER_PATH_MODE"}},
	} {
		got, err := sessionConfig("browser", cfg, cache)
		if err != nil {
			t.Fatal(err)
		}
		for i, arg := range got.Args {
			if arg == "--file-paths" && got.Args[i+1] == "absolute" {
				t.Fatal("overrode explicit path mode")
			}
		}
	}
}

func TestServerEnvironmentIsLocal(t *testing.T) {
	t.Setenv("TMPDIR", "/parent-temp")
	t.Setenv("EXPLICIT_TEMP", "/explicit-temp")
	for _, tc := range []struct {
		cfg  ServerConfig
		want string
	}{
		{ServerConfig{tmpDir: "/session/mcp/a/tmp"}, "/session/mcp/a/tmp"},
		{ServerConfig{tmpDir: "/session/mcp/a/tmp", Env: map[string]string{"TMPDIR": "EXPLICIT_TEMP"}}, "/explicit-temp"},
	} {
		env, err := buildServerEnv(tc.cfg)
		if err != nil {
			t.Fatal(err)
		}
		count := 0
		for _, value := range env {
			if strings.HasPrefix(value, "TMPDIR=") {
				count++
				if value != "TMPDIR="+tc.want {
					t.Fatal(value)
				}
			}
		}
		if count != 1 {
			t.Fatalf("TMPDIR count: %d", count)
		}
		if os.Getenv("TMPDIR") != "/parent-temp" {
			t.Fatal("mutated process environment")
		}
	}
	env, err := buildServerEnv(ServerConfig{})
	if err != nil {
		t.Fatal(err)
	}
	for _, value := range env {
		if strings.HasPrefix(value, "TMPDIR=") {
			t.Fatal("unscoped process inherited TMPDIR")
		}
	}
}

func TestManagerOutputLifecycle(t *testing.T) {
	old := utils.CacheBase()
	t.Cleanup(func() { utils.SetCacheBase(old) })
	cache := t.TempDir()
	utils.SetCacheBase(cache)
	var configs []ServerConfig
	var clients []*fakeClient
	m := newTestManager(func(_ context.Context, _ string, cfg ServerConfig) (serverClient, error) {
		configs = append(configs, cfg)
		client := &fakeClient{tools: []Tool{{Name: "browser_take_screenshot", Description: "Take a screenshot", InputSchema: json.RawMessage(`{"type":"object"}`)}}}
		clients = append(clients, client)
		return client, nil
	})
	defer m.Close()
	cfg := map[string]ServerConfig{"browser": {Command: "playwright-mcp", Lazy: true}, "shared": {URL: "http://localhost/mcp"}}
	for i := 0; i < 2; i++ {
		tools, errs := m.Sync(context.Background(), cfg)
		if len(errs) > 0 {
			t.Fatal(errs)
		}
		for _, tool := range tools {
			if tool.Server == "shared" && strings.Contains(tool.Description, cache) {
				t.Fatal("advertised host output for shared server")
			}
		}
		active, err := m.Activate("browser")
		if err != nil || len(active) != 1 || !strings.Contains(active[0].Description, configs[0].outputDir) || !strings.Contains(active[0].Description, "absolute file paths") {
			t.Fatalf("missing output guidance: %+v, %v", active, err)
		}
	}
	if len(configs) != 2 {
		t.Fatalf("reconnected unchanged servers: %d", len(configs))
	}
	utils.SetCacheBase(t.TempDir())
	if _, errs := m.Sync(context.Background(), cfg); len(errs) > 0 {
		t.Fatal(errs)
	}
	if len(configs) != 3 || !clients[0].closed || clients[1].closed {
		t.Fatal("cache change must reconnect only the local server")
	}
	if configs[0].outputDir == configs[2].outputDir {
		t.Fatal("reconnected with stale output directory")
	}
}

func TestResourceLinkGuidanceAndNoProseRewriting(t *testing.T) {
	r := Result{StructuredContent: json.RawMessage(`{"ok":true}`), Content: []json.RawMessage{
		json.RawMessage(`{"type":"resource_link","uri":"file:///remote/screenshot.png"}`),
	}}
	got := r.Text()
	for _, want := range []string{`{"ok":true}`, "file:///remote/screenshot.png", "not a verified local path", "export/download", "does not automatically fetch"} {
		if !strings.Contains(got, want) {
			t.Fatalf("missing %q: %s", want, got)
		}
	}
	prose := "Saved screenshot to /tmp/remote.png"
	if got := textResult(prose).Text(); got != prose {
		t.Fatalf("rewrote server prose: %s", got)
	}
}

func TestUnsupportedMediaExportGuidance(t *testing.T) {
	for _, raw := range []json.RawMessage{
		json.RawMessage(`{"type":"image","data":"..."}`),
		json.RawMessage(`{"type":"audio","data":"..."}`),
		json.RawMessage(`{"type":"resource","resource":{"uri":"file:///remote/media.png","blob":"aGVsbG8="}}`),
	} {
		got := (Result{Content: []json.RawMessage{raw}}).Text()
		if !strings.Contains(got, "not imported locally") || !strings.Contains(got, "export/download") {
			t.Fatal(got)
		}
		if strings.Contains(string(raw), "file://") && !strings.Contains(got, "file:///remote/media.png") {
			t.Fatal("dropped resource URI")
		}
	}
}

func TestSessionConfigDirectoryFailure(t *testing.T) {
	cache := filepath.Join(t.TempDir(), "not-a-directory")
	if err := os.WriteFile(cache, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := sessionConfig("browser", ServerConfig{Command: "playwright-mcp"}, cache); err == nil {
		t.Fatal("must not advertise an uncreatable output directory")
	}
	// An HTTP server does not need (or create) any local output directory.
	cfg := ServerConfig{URL: "https://browser.invalid/mcp"}
	got, err := sessionConfig("browser", cfg, cache)
	if err != nil || !configEqual(got, cfg) {
		t.Fatalf("shared server depends on local storage: %v", err)
	}
}
