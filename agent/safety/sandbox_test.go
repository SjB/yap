package safety

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"boers.email/yap/agent/utils"
)

// reset clears the sandbox policy and availability cache so tests are isolated.
func reset() {
	sandboxPolicy = SandboxConfig{}
	sandboxAvail = -1
	sandboxWarned = false
}

func requireBwrap(t *testing.T) {
	t.Helper()
	if _, err := exec.LookPath("bwrap"); err != nil {
		t.Skip("bwrap not installed")
	}
	if err := probe(); err != nil {
		t.Skipf("bwrap unusable: %v", err)
	}
}

func TestSandboxViolated(t *testing.T) {
	if !SandboxViolated("sh: line 1: /etc/x: Read-only file system", 1) {
		t.Fatal("expected a write-barrier violation")
	}
	if SandboxViolated("hello world", 1) {
		t.Fatal("false positive on ordinary output")
	}
	if SandboxViolated("cat: Read-only file system", 0) {
		t.Fatal("zero exit must not escalate, even with the phrase present")
	}
	if SandboxViolated("command failed: Read-only file system for /etc/x", 1) {
		t.Fatal("the phrase must be the trailing strerror to trip")
	}
}

func TestSandboxActiveRespectsDisabled(t *testing.T) {
	reset()
	SetSandboxConfig(SandboxConfig{Enabled: false})
	if SandboxActive() {
		t.Fatal("disabled sandbox should not be active")
	}
}

func TestWritableDirs(t *testing.T) {
	reset()
	assets := t.TempDir()
	utils.SetAssetsBase(assets)
	defer utils.SetAssetsBase("")

	home, err := os.UserHomeDir()
	if err != nil {
		t.Skip("no home dir")
	}
	sandboxPolicy = SandboxConfig{AllowWrite: []string{"~/cache"}}

	got := WritableDirs("/srv/proj")
	want := map[string]bool{
		"/srv/proj":                  true,
		assets:                       true,
		filepath.Join(home, "cache"): true,
	}
	for _, g := range got {
		if !want[g] {
			t.Fatalf("unexpected writable dir %q", g)
		}
		delete(want, g)
	}
	if len(want) != 0 {
		t.Fatalf("missing writable dirs: %v", want)
	}

	// The session cache dir is part of the allowlist: the model is told to put
	// disposable downloads and /tmp scratch there, so write/edit must not
	// prompt for what bash may already write.
	cache := t.TempDir()
	utils.SetCacheBase(cache)
	defer utils.SetCacheBase("")
	found := false
	for _, g := range WritableDirs("/srv/proj") {
		if g == cache {
			found = true
		}
	}
	if !found {
		t.Fatalf("session cache dir missing from the writable allowlist")
	}

	// "/" and the temp dir are never writable (the temp dir is the private tmpfs).
	got = WritableDirs("/")
	for _, g := range got {
		if g == "/" || g == os.TempDir() || g == "/tmp" {
			t.Fatalf("forbidden writable dir %q", g)
		}
	}
}

func TestShadowPaths(t *testing.T) {
	reset()
	home, err := os.UserHomeDir()
	if err != nil {
		t.Skip("no home dir")
	}
	sandboxPolicy = SandboxConfig{DenyRead: []string{"~/private"}}
	paths := shadowPaths()

	want := map[string]bool{
		filepath.Join(home, "private"): true, // the configured extra, ~-expanded
		filepath.Join(home, ".ssh"):    true, // a built-in secret dir
	}
	for _, p := range paths {
		delete(want, p)
	}
	if len(want) != 0 {
		t.Fatalf("expected shadow paths missing: %v (got %v)", want, paths)
	}
}

// File deny-read entries must be shadowed too, not only directories.
func TestSandboxShadowsConfiguredFile(t *testing.T) {
	reset()
	project := t.TempDir()
	secret := filepath.Join(project, "token")
	if err := os.WriteFile(secret, []byte("private"), 0o600); err != nil {
		t.Fatal(err)
	}
	SetSandboxConfig(SandboxConfig{Enabled: true, DenyRead: []string{secret}})
	args := sandboxSetup(project)
	found := false
	for i := 0; i+2 < len(args); i++ {
		if args[i] == "--ro-bind" && args[i+1] == "/dev/null" && args[i+2] == secret {
			found = true
		}
	}
	if !found {
		t.Fatalf("deny-read file not shadowed by /dev/null: %v", args)
	}
	t.Run("runtime", func(t *testing.T) {
		requireBwrap(t)
		out, err := SandboxWrap("cat "+secret+"; echo done", project, project).CombinedOutput()
		if err != nil || strings.Contains(string(out), "private") || !strings.Contains(string(out), "done") {
			t.Fatalf("file shadow failed: %q (%v)", out, err)
		}
	})
}

func TestSandboxWrapArgs(t *testing.T) {
	reset()
	cmd := SandboxWrap("echo hi", "/srv/proj", "/srv/external")
	if cmd.Dir != "/srv/external" {
		t.Fatalf("execution cwd: %q", cmd.Dir)
	}
	args := cmd.Args[1:] // drop "bwrap"
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "--ro-bind / /") {
		t.Fatalf("missing read-only root: %v", args)
	}
	if !strings.Contains(joined, "--tmpfs "+os.TempDir()) {
		t.Fatalf("missing private tmpfs: %v", args)
	}
	if !strings.Contains(joined, "--bind /srv/proj /srv/proj") {
		t.Fatalf("missing project bind: %v", args)
	}
	if strings.Contains(joined, "--bind /srv/external /srv/external") {
		t.Fatalf("execution cwd became writable: %v", args)
	}
	// the command runs after the `--` separator
	last := args[len(args)-4:]
	if last[0] != "--" || last[1] != "bash" || last[2] != "-c" {
		t.Fatalf("expected `-- bash -c`, got %v", last)
	}
	if last[3] != "echo hi" {
		t.Fatalf("expected the command last, got %q", last[3])
	}
}

// Session scratch uses its host path; hard-coded /tmp stays private per call.
func TestSandboxSetupPreservesTempPath(t *testing.T) {
	reset()
	cache := t.TempDir()
	utils.SetCacheBase(cache)
	defer utils.SetCacheBase("")
	args := sandboxSetup("/srv/proj")
	joined := strings.Join(args, " ")
	tmp := filepath.Join(cache, "tmp")
	for _, want := range []string{"--tmpfs /tmp", "--bind " + tmp + " " + tmp, "--setenv TMPDIR " + tmp} {
		if !strings.Contains(joined, want) {
			t.Fatalf("missing %q: %v", want, args)
		}
	}
	for i := 0; i+2 < len(args); i++ {
		if args[i] == "--bind" && args[i+1] != args[i+2] {
			t.Fatalf("path remapping: %v", args[i:i+3])
		}
	}
}

func TestSandboxTempPersistsAtHostPath(t *testing.T) {
	requireBwrap(t)
	reset()
	project := t.TempDir()
	cache := t.TempDir()
	utils.SetCacheBase(cache)
	defer utils.SetCacheBase("")
	SetSandboxConfig(SandboxConfig{Enabled: true})
	if out, err := SandboxWrap(`echo hello > "$TMPDIR/persist.txt"; echo private > /tmp/yap-private.txt`, project, project).CombinedOutput(); err != nil {
		t.Fatalf("write scratch: %q %v", out, err)
	}
	path := filepath.Join(cache, "tmp", "persist.txt")
	if data, err := os.ReadFile(path); err != nil || string(data) != "hello\n" {
		t.Fatalf("literal host path: %q %v", data, err)
	}
	t.Run("host Neovim gf", func(t *testing.T) {
		if _, err := exec.LookPath("nvim"); err != nil {
			t.Skip("nvim not installed")
		}
		// Run outside bwrap, with no Yap path resolver or gf mappings.
		lua := `lua vim.api.nvim_buf_set_lines(0,0,-1,false,{` + strconv.Quote(path) + `}); vim.cmd("normal! gf"); assert(vim.api.nvim_buf_get_name(0)==` + strconv.Quote(path) + `); assert(vim.api.nvim_buf_get_lines(0,0,1,false)[1]=="hello")`
		out, err := exec.Command("nvim", "--headless", "-u", "NONE", "-i", "NONE", "-n", "-c", lua, "-c", "qa!").CombinedOutput()
		if err != nil || len(out) != 0 {
			t.Fatalf("gf: %q %v", out, err)
		}
	})
	out, err := SandboxWrap(`cat "$TMPDIR/persist.txt"; test ! -e /tmp/yap-private.txt`, project, project).CombinedOutput()
	if err != nil || string(out) != "hello\n" {
		t.Fatalf("scratch lifetime: %q %v", out, err)
	}
}

func TestBuildCacheDirs(t *testing.T) {
	cache := t.TempDir()
	utils.SetCacheBase(cache)
	defer utils.SetCacheBase("")

	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		t.Skip("no home dir")
	}
	userCache, _ := os.UserCacheDir()
	if userCache == "" {
		userCache = filepath.Join(home, ".cache")
	}

	dirs := buildCacheDirs()
	if len(dirs) < 2 {
		t.Fatalf("expected the session cache dir and the XDG cache home, got %v", dirs)
	}
	if dirs[0] != cache {
		t.Fatalf("buildCacheDirs should lead with the session cache dir, got %q", dirs[0])
	}
	if dirs[1] != userCache {
		t.Fatalf("buildCacheDirs should bind the XDG cache home, got %q", dirs[1])
	}

	// The off-XDG defaults resolve relative to the home dir; clear the env
	// overrides so the defaults are exercised deterministically.
	for _, v := range []string{"GOMODCACHE", "CARGO_HOME", "RUSTUP_HOME", "npm_config_cache", "GRADLE_USER_HOME", "PNPM_STORE_DIR"} {
		t.Setenv(v, "")
	}
	dirs = buildCacheDirs()
	joined := strings.Join(dirs, "\n")
	for _, want := range []string{
		filepath.Join(home, "go", "pkg", "mod"),
		filepath.Join(home, ".cargo", "registry"),
		filepath.Join(home, ".cargo", "git"),
		filepath.Join(home, ".rustup"),
		filepath.Join(home, ".npm"),
		filepath.Join(home, ".m2", "repository"),
		filepath.Join(home, ".gradle", "caches"),
		filepath.Join(home, ".local", "share", "pnpm", "store"),
	} {
		if !strings.Contains(joined, want) {
			t.Fatalf("buildCacheDirs missing off-XDG cache %q: %v", want, dirs)
		}
	}
}

// A tool-home env override binds the cache subdirs, never the home root, so
// the credential files next to the cache stay read-only.
func TestBuildCacheDirsEnvOverride(t *testing.T) {
	t.Setenv("CARGO_HOME", "/srv/cargo")
	dirs := buildCacheDirs()
	seen := map[string]bool{}
	for _, d := range dirs {
		seen[d] = true
	}
	if !seen[filepath.Join("/srv/cargo", "registry")] || !seen[filepath.Join("/srv/cargo", "git")] {
		t.Fatalf("expected CARGO_HOME cache subdirs, got %v", dirs)
	}
	if seen["/srv/cargo"] {
		t.Fatalf("CARGO_HOME root must not be bound (it holds credentials.toml)")
	}
}

func TestBuildCacheDirsNoSession(t *testing.T) {
	utils.SetCacheBase("")
	dirs := buildCacheDirs()
	for _, d := range dirs {
		if d == "" {
			t.Fatalf("buildCacheDirs must not include an empty session cache dir: %v", dirs)
		}
	}
}

// TestWrapEnforcesWriteBarrier runs bwrap end to end: writes outside the
// allowlist fail with EROFS, writes to the project dir succeed.
func TestWrapEnforcesWriteBarrier(t *testing.T) {
	requireBwrap(t)
	reset()
	project := t.TempDir()
	SetSandboxConfig(SandboxConfig{Enabled: true})

	out, err := SandboxWrap("echo hi > /etc/yap-sandbox-test.txt", project, project).CombinedOutput()
	if err == nil {
		t.Fatal("write to /etc should fail")
	}
	if !strings.Contains(string(out), "Read-only file system") {
		t.Fatalf("expected read-only error, got %q", out)
	}

	out, err = SandboxWrap("echo hi > wrote.txt && cat wrote.txt", project, project).CombinedOutput()
	if err != nil || !strings.Contains(string(out), "hi") {
		t.Fatalf("project write: %q %v", out, err)
	}
}

// TestWrapShadowsSecretDir verifies a deny-read directory is hidden (empty)
// inside the sandbox, even when it sits under the writable project dir.
func TestWrapShadowsSecretDir(t *testing.T) {
	requireBwrap(t)
	reset()
	project := t.TempDir()
	secret := filepath.Join(project, "secrets")
	if err := os.MkdirAll(secret, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(secret, "token"), []byte("s3cr3t"), 0o600); err != nil {
		t.Fatal(err)
	}
	SetSandboxConfig(SandboxConfig{Enabled: true, DenyRead: []string{secret}})

	out, _ := SandboxWrap("cat "+filepath.Join(secret, "token")+"; echo done", project, project).CombinedOutput()
	if strings.Contains(string(out), "s3cr3t") {
		t.Fatalf("secret leaked: %q", out)
	}
	if !strings.Contains(string(out), "done") {
		t.Fatalf("command did not complete: %q", out)
	}
}

func TestIsWritablePath(t *testing.T) {
	reset()
	proj := t.TempDir()
	utils.SetFrontendCwd(proj)
	defer utils.SetFrontendCwd("")

	// Absolute path under the project is writable.
	if !IsWritablePath(filepath.Join(proj, "sub", "file.txt")) {
		t.Fatal("project path should be writable")
	}
	// A relative path resolves against the frontend cwd (the project).
	if !IsWritablePath("relative/file.txt") {
		t.Fatal("relative path under the project should be writable")
	}
	// The system temp dir is writable (scratch writes never prompt).
	if !IsWritablePath(filepath.Join(os.TempDir(), "x.txt")) {
		t.Fatal("temp dir should be writable")
	}
	// Anything outside the project + temp is not writable.
	if IsWritablePath("/etc/hostname") {
		t.Fatal("/etc should not be writable")
	}
	if IsWritablePath("/home/elsewhere/file.txt") {
		t.Fatal("an unrelated home path should not be writable")
	}

	// A symlink out of the project resolves outside and is not writable.
	// (The target must be genuinely outside the writable set — not another
	// temp dir, which is writable by design.)
	link := filepath.Join(proj, "escape")
	if err := os.Symlink("/etc", link); err != nil {
		t.Skip("symlinks unavailable")
	}
	if IsWritablePath(filepath.Join(link, "hostname")) {
		t.Fatal("a symlink escaping the project should not be writable")
	}
}

func TestOutsideWritableRule(t *testing.T) {
	reset()
	proj := t.TempDir()
	utils.SetFrontendCwd(proj)
	defer utils.SetFrontendCwd("")

	rule := OutsideWritableRule("writes outside the project")
	if rule.Match("") {
		t.Fatal("empty path should not match")
	}
	if rule.Match("in-project.txt") {
		t.Fatal("a path under the project should not match")
	}
	if !rule.Match("/etc/passwd") {
		t.Fatal("a path outside the project should match")
	}
}
