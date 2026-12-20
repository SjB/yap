package tools

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/utils"
	"boers.email/yap/agent/wire"
)

func TestBashBasic(t *testing.T) {
	r, _, err := run(t, "bash", `{"command":"echo hello; echo err >&2"}`)
	if err != nil {
		t.Fatalf("bash: %v", err)
	}
	// stdout and stderr are merged into one result
	if !strings.Contains(r, "hello") || !strings.Contains(r, "err") {
		t.Fatalf("merged output: %q", r)
	}
}

func TestBashDoesNotInheritCredentials(t *testing.T) {
	for _, sandboxed := range []bool{false, true} {
		t.Run(fmt.Sprintf("sandboxed=%t", sandboxed), func(t *testing.T) {
			if sandboxed {
				requireSandbox(t)
			}
			safety.SetSandboxConfig(safety.SandboxConfig{Enabled: sandboxed})
			t.Cleanup(func() { safety.SetSandboxConfig(safety.SandboxConfig{}) })
			if sandboxed && !safety.SandboxActive() {
				t.Skip("bwrap unavailable or unusable")
			}
			t.Setenv("OPENAI_API_KEY", "dummy-test-credential")
			t.Setenv("YAP_TEST_RUNTIME", "runtime-kept")
			// Check presence, not the credential value: no secret is printed.
			text, _, err := run(t, "bash", `{"command":"test -z \"${OPENAI_API_KEY+x}\" && printf '%s' \"$YAP_TEST_RUNTIME\""}`)
			if err != nil || text != "runtime-kept" {
				t.Fatalf("filtered command environment: %q, %v", text, err)
			}
			if os.Getenv("OPENAI_API_KEY") != "dummy-test-credential" {
				t.Fatal("parent credential changed")
			}
		})
	}
}

func TestBashExitCode(t *testing.T) {
	r, _, err := run(t, "bash", `{"command":"exit 3"}`)
	if err != nil {
		t.Fatalf("bash: %v", err)
	}
	if !strings.Contains(r, "[exit code 3]") {
		t.Fatalf("exit code: %q", r)
	}
}

func TestBashEmptyCommand(t *testing.T) {
	if _, _, err := run(t, "bash", `{"command":"   "}`); err == nil || !strings.Contains(err.Error(), "empty command") {
		t.Fatalf("empty command: %v", err)
	}
}

// withSandboxApproval installs an approval reply channel that answers every
// request with `approved`, and re-enables the default (unsandboxed) policy on
// cleanup.
func withSandboxApproval(t *testing.T, approved bool) {
	t.Helper()
	approvalIDs := make(chan string, 10)
	oldWriter := wire.SetFrameWriter(approvalIDWriter{ids: approvalIDs})
	oldReplies := wire.ApprovalReplies
	replies := make(chan wire.ApprovalReply)
	wire.ApprovalReplies = replies
	go func() {
		for id := range approvalIDs {
			replies <- wire.ApprovalReply{ID: id, Approved: approved}
		}
	}()
	t.Cleanup(func() {
		wire.SetFrameWriter(oldWriter)
		close(approvalIDs)
		wire.ApprovalReplies = oldReplies
		safety.SetSandboxConfig(safety.SandboxConfig{}) // back to unsandboxed for other tests
	})
}

func requireSandbox(t *testing.T) {
	t.Helper()
	if _, err := exec.LookPath("bwrap"); err != nil {
		t.Skip("bwrap not installed")
	}
}

// requireWritableHome skips when the home directory cannot be written to. The
// sandbox tests use $HOME as the probe: a write there is read-only inside the
// sandbox (EROFS) but must succeed once a run is unsandboxed. That
// unsandboxed half is untestable when the test process itself cannot write to
// home, e.g. when the suite runs inside yap's own sandbox.
func requireWritableHome(t *testing.T) string {
	t.Helper()
	home, err := os.UserHomeDir()
	if err != nil {
		t.Skip("no home dir")
	}
	probe := filepath.Join(home, fmt.Sprintf(".yap-writable-probe-%d", time.Now().UnixNano()))
	f, err := os.Create(probe)
	if err != nil {
		t.Skipf("home dir not writable: %v", err)
	}
	f.Close()
	_ = os.Remove(probe)
	return home
}

// TestBashSandboxDenied: a write outside the allowlist (the read-only home) is
// blocked by the kernel, and the denial stands when the human refuses the
// unsandboxed re-run.
func TestBashSandboxDenied(t *testing.T) {
	requireSandbox(t)
	home, err := os.UserHomeDir()
	if err != nil {
		t.Skip("no home dir")
	}
	withSandboxApproval(t, false)
	safety.SetSandboxConfig(safety.SandboxConfig{Enabled: true})

	target := filepath.Join(home, fmt.Sprintf("yap-sandbox-deny-%d", time.Now().UnixNano()))
	project := t.TempDir()
	r, _, err := run(t, "bash", `{"command":"echo hi > `+target+`","cwd":"`+project+`"}`)
	if err != nil {
		t.Fatalf("bash: %v", err)
	}
	if !strings.Contains(r, "Read-only file system") {
		t.Fatalf("expected read-only failure, got %q", r)
	}
	if !strings.Contains(r, "approval denied") {
		t.Fatalf("expected denial note, got %q", r)
	}
	if _, statErr := os.Stat(target); statErr == nil {
		t.Fatalf("file should not exist after denial: %s", target)
	}
}

// TestBashSandboxApproved: the same write, but the human approves the
// unsandboxed re-run, so the command executes for real.
func TestBashSandboxApproved(t *testing.T) {
	requireSandbox(t)
	home := requireWritableHome(t)
	withSandboxApproval(t, true)
	safety.SetSandboxConfig(safety.SandboxConfig{Enabled: true})

	target := filepath.Join(home, fmt.Sprintf("yap-sandbox-approve-%d", time.Now().UnixNano()))
	t.Cleanup(func() { _ = os.Remove(target) })
	project := t.TempDir()
	r, _, err := run(t, "bash", `{"command":"echo approved > `+target+` && cat `+target+`","cwd":"`+project+`"}`)
	if err != nil {
		t.Fatalf("bash: %v", err)
	}
	if !strings.Contains(r, "approved") {
		t.Fatalf("expected approved re-run to write the file, got %q", r)
	}
	data, statErr := os.ReadFile(target)
	if statErr != nil || !strings.Contains(string(data), "approved") {
		t.Fatalf("file not written on approval: %v %q", statErr, data)
	}
}

// TestBashPreApprovedRunsUnsandboxed: a command that matched a static guard
// rule (e.g. `git push --force`) was already approved before it ran, so it
// runs unsandboxed — it must not hit the write barrier, which would prompt the
// human a second time for the same command.
func TestBashPreApprovedRunsUnsandboxed(t *testing.T) {
	requireSandbox(t)
	home := requireWritableHome(t)
	withSandboxApproval(t, false)
	safety.SetSandboxConfig(safety.SandboxConfig{Enabled: true})

	target := filepath.Join(home, fmt.Sprintf("yap-sandbox-preapproved-%d", time.Now().UnixNano()))
	t.Cleanup(func() { _ = os.Remove(target) })
	project := t.TempDir()
	// The redirect to $HOME is the probe: it fails EROFS under the sandbox, so
	// a pre-approved (unsandboxed) run is the only way it succeeds.
	r, _, err := run(t, "bash", `{"command":"git push --force origin main > `+target+` 2>&1; echo rc=$?","cwd":"`+project+`"}`)
	if err != nil {
		t.Fatalf("bash: %v", err)
	}
	if strings.Contains(r, "Read-only file system") {
		t.Fatalf("pre-approved command should not be sandboxed: %q", r)
	}
	if _, statErr := os.Stat(target); statErr != nil {
		t.Fatalf("expected the redirect to succeed unsandboxed: %v", statErr)
	}
}

// Without a cwd argument the command runs in the frontend's cwd, which is
// sent with every turn — the backend process cwd is fixed at spawn and goes
// stale after a :cd.
func TestBashDefaultsToFrontendCwd(t *testing.T) {
	old := utils.FrontendCwd()
	defer utils.SetFrontendCwd(old)
	dir := t.TempDir()
	utils.SetFrontendCwd(dir)
	r, _, err := run(t, "bash", `{"command":"pwd"}`)
	if err != nil {
		t.Fatalf("bash: %v", err)
	}
	// `pwd` reports the resolved path, which may differ from the temp dir
	// when the temp root itself is a symlink.
	want, err := filepath.EvalSymlinks(dir)
	if err != nil {
		want = dir
	}
	if !strings.Contains(r, want) {
		t.Fatalf("cwd not applied: %q (want %s)", r, want)
	}
	// an explicit cwd still wins
	other := t.TempDir()
	r, _, err = run(t, "bash", `{"command":"pwd","cwd":"`+other+`"}`)
	if err != nil || !strings.Contains(r, other) {
		t.Fatalf("explicit cwd: %q %v", r, err)
	}
}

func TestBashExternalCwdDoesNotGrantWriteAuthority(t *testing.T) {
	requireSandbox(t)
	root := t.TempDir()
	if root == "/tmp" || strings.HasPrefix(root, "/tmp/") {
		t.Skip("set TMPDIR outside /tmp so the external fixture remains visible through the read-only root")
	}
	// Keep the fixture outside every writable cache and private temp mount.
	for _, name := range []string{"HOME", "XDG_CACHE_HOME", "GOCACHE", "GOMODCACHE", "CARGO_HOME", "RUSTUP_HOME", "npm_config_cache", "GRADLE_USER_HOME", "PNPM_STORE_DIR", "TMPDIR"} {
		dir := filepath.Join(root, name)
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
		t.Setenv(name, dir)
	}
	oldCwd, oldAssets, oldCache := utils.FrontendCwd(), utils.AssetsBase(), utils.CacheBase()
	t.Cleanup(func() {
		utils.SetFrontendCwd(oldCwd)
		utils.SetAssetsBase(oldAssets)
		utils.SetCacheBase(oldCache)
	})
	utils.SetAssetsBase(filepath.Join(root, "assets"))
	utils.SetCacheBase(filepath.Join(root, "cache"))
	withSandboxApproval(t, false)
	safety.SetSandboxConfig(safety.SandboxConfig{Enabled: true})
	if !safety.SandboxActive() {
		t.Skip("bwrap unavailable or unusable")
	}
	for _, frontend := range []bool{true, false} {
		t.Run(fmt.Sprintf("frontend=%t", frontend), func(t *testing.T) {
			project := filepath.Join(root, fmt.Sprintf("project-%t", frontend))
			external := filepath.Join(root, fmt.Sprintf("external-%t", frontend))
			for _, dir := range []string{project, external} {
				if err := os.MkdirAll(dir, 0o700); err != nil {
					t.Fatal(err)
				}
			}
			if err := os.WriteFile(filepath.Join(external, "readable"), []byte("external-readable\n"), 0o600); err != nil {
				t.Fatal(err)
			}
			if frontend {
				utils.SetFrontendCwd(project)
			} else {
				utils.SetFrontendCwd("")
				t.Chdir(project)
			}
			command := "pwd; cat readable; echo project-write > " + strconv.Quote(filepath.Join(project, "allowed")) + "; echo blocked > blocked"
			raw, err := json.Marshal(bashArgs{Command: command, Cwd: external})
			if err != nil {
				t.Fatal(err)
			}
			text, _, err := run(t, "bash", string(raw))
			if err != nil {
				t.Fatalf("bash: %v", err)
			}
			if _, err := os.Stat(filepath.Join(external, "blocked")); !os.IsNotExist(err) {
				t.Fatalf("external cwd became writable: %v", err)
			}
			for _, want := range []string{external, "external-readable", "Read-only file system", "approval denied"} {
				if !strings.Contains(text, want) {
					t.Fatalf("missing %q: %q", want, text)
				}
			}
			if data, err := os.ReadFile(filepath.Join(project, "allowed")); err != nil || string(data) != "project-write\n" {
				t.Fatalf("trusted project write: %q %v", data, err)
			}
		})
	}
}
