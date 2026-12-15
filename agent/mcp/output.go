package mcp

import (
	"crypto/sha256"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// sessionConfig only changes processes Yap launches, never HTTP/shared servers.
// Keep runtime paths in the connection config: a cache-root change must restart
// the subprocess rather than advertising a directory it never received.
func sessionConfig(name string, cfg ServerConfig, cache string) (ServerConfig, error) {
	transport, err := selectTransport(cfg)
	if err != nil || transport != "stdio" || cache == "" {
		return cfg, err
	}
	root, err := filepath.Abs(cache)
	if err != nil {
		return cfg, err
	}
	// Include a hash of the original name: sanitization alone makes e.g.
	// "a/b" and "a_b" share a directory.
	sum := sha256.Sum256([]byte(name))
	dir := filepath.Join(root, "mcp", fmt.Sprintf("%s-%x", sanitize(name, maxServerRunes), sum[:8]))
	cfg.tmpDir = filepath.Join(dir, "tmp")
	if err := os.MkdirAll(cfg.tmpDir, 0o700); err != nil {
		return cfg, err
	}
	if isPlaywright(cfg) && !hasFlag(cfg.Args, "--output-dir") && cfg.Env["PLAYWRIGHT_MCP_OUTPUT_DIR"] == "" {
		cfg.outputDir = filepath.Join(dir, "output")
		if err := os.MkdirAll(cfg.outputDir, 0o700); err != nil {
			return cfg, err
		}
		cfg.Args = append(append([]string(nil), cfg.Args...), "--output-dir", cfg.outputDir)
	}
	if isPlaywright(cfg) && !hasFlag(cfg.Args, "--file-paths") && cfg.Env["PLAYWRIGHT_MCP_FILE_PATHS"] == "" {
		cfg.Args = append(append([]string(nil), cfg.Args...), "--file-paths", "absolute")
	}
	return cfg, nil
}

// Recognize the upstream executable/package, not the user-chosen server name
// or arbitrary wrappers which may not accept Playwright's CLI flags.
func isPlaywright(cfg ServerConfig) bool {
	if filepath.Base(cfg.Command) == "playwright-mcp" {
		return true
	}
	command := filepath.Base(cfg.Command)
	if command != "npx" && command != "pnpm" && command != "bunx" {
		return false
	}
	for _, arg := range cfg.Args {
		if arg == "@playwright/mcp" || strings.HasPrefix(arg, "@playwright/mcp@") {
			return true
		}
	}
	return false
}

func hasFlag(args []string, flag string) bool {
	for _, arg := range args {
		if arg == flag || strings.HasPrefix(arg, flag+"=") {
			return true
		}
	}
	return false
}

func outputGuidance(dir string) string {
	return fmt.Sprintf("\nYap session output directory: %s. For file-producing calls, use absolute file paths inside this directory, not /tmp or a relative filename. Copy artifacts to the session assets directory if they must be kept.", dir)
}
