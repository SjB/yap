package utils

import (
	"os"
	"path/filepath"
	"testing"
)

func TestExpandHome(t *testing.T) {
	h, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}

	// ~ and ~/ expand to the home directory
	if got := ExpandHome("~"); got != h {
		t.Fatalf("bare ~: got %q want %q", got, h)
	}
	if got := ExpandHome("~/x.py"); got != filepath.Join(h, "x.py") {
		t.Fatalf("~/path: got %q", got)
	}

	// non-~ paths pass through unchanged (absolute, relative, ~user/)
	for _, p := range []string{"/etc/passwd", "foo.py", "~someone/x"} {
		if got := ExpandHome(p); got != p {
			t.Fatalf("pass-through %q: got %q", p, got)
		}
	}
}

func TestConfigDir(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	// An absolute $XDG_CONFIG_HOME wins and gets yap's own subdirectory.
	xdg := t.TempDir()
	t.Setenv("XDG_CONFIG_HOME", xdg)
	if got, want := ConfigDir(), filepath.Join(xdg, "yap"); got != want {
		t.Fatalf("absolute XDG: got %q want %q", got, want)
	}

	// A relative one is ignored (the XDG spec and the Lua side both refuse
	// it), so a bad value cannot move yap's state into the project dir.
	t.Setenv("XDG_CONFIG_HOME", "relative/path")
	if got, want := ConfigDir(), filepath.Join(home, ".config", "yap"); got != want {
		t.Fatalf("relative XDG: got %q want %q", got, want)
	}

	// Unset falls back to ~/.config/yap too.
	t.Setenv("XDG_CONFIG_HOME", "")
	if got, want := ConfigDir(), filepath.Join(home, ".config", "yap"); got != want {
		t.Fatalf("unset XDG: got %q want %q", got, want)
	}
}

func TestScratchBase(t *testing.T) {
	// No session cache dir: scratch falls back to the system temp dir.
	SetCacheBase("")
	if got := ScratchBase(); got != os.TempDir() {
		t.Fatalf("no session: got %q want %q", got, os.TempDir())
	}

	// With a session cache dir, scratch is that dir (created on demand).
	dir := t.TempDir()
	SetCacheBase(dir)
	defer SetCacheBase("")
	if got := ScratchBase(); got != dir {
		t.Fatalf("session: got %q want %q", got, dir)
	}
}

func TestSessionPathsPreserveIdentity(t *testing.T) {
	dir := t.TempDir()
	SetCacheBase(dir)
	defer SetCacheBase("")
	tmp := SessionTmp()
	if tmp != filepath.Join(dir, "tmp") {
		t.Fatalf("unexpected TMPDIR: %q", tmp)
	}
	if st, err := os.Stat(tmp); err != nil || !st.IsDir() {
		t.Fatalf("temp directory: %v", err)
	}
	for _, p := range []string{"/tmp", "/tmp/x.json", filepath.Join(tmp, "x.json")} {
		if got := ToolPath(p); got != p {
			t.Fatalf("path alias: %q became %q", p, got)
		}
	}
	SetCacheBase("")
	if got := SessionTmp(); got != "" {
		t.Fatalf("one-shot TMPDIR: %q", got)
	}
}

func TestResolvePath(t *testing.T) {
	dir := t.TempDir()
	real := filepath.Join(dir, "real")
	if err := os.Mkdir(real, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(dir, "link")
	if err := os.Symlink(real, link); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}

	// an existing symlinked path resolves
	got, err := ResolvePath(filepath.Join(link, "sub", "f.txt"))
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(real, "sub", "f.txt"); got != want {
		t.Fatalf("resolve: got %q want %q", got, want)
	}

	// a non-existent leaf resolves its existing ancestors and keeps the tail
	got, err = ResolvePath(filepath.Join(dir, "missing", "f.txt"))
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(dir, "missing", "f.txt"); got != want {
		t.Fatalf("resolve tail: got %q want %q", got, want)
	}
}

func TestResolvePathSymlinkComponents(t *testing.T) {
	dir := t.TempDir()
	real, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(real, "outside", "missing")
	link := filepath.Join(dir, "link")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ path, want string }{
		{link, target},
		{link + "/child", target + "/child"},
		{link + "/../file", filepath.Join(real, "outside", "file")},
	} {
		got, err := ResolvePath(tc.path)
		if err != nil || got != tc.want {
			t.Errorf("ResolvePath(%q) = %q, %v; want %q", tc.path, got, err, tc.want)
		}
	}
	relative := filepath.Join(dir, "relative")
	if err := os.Symlink("outside/missing", relative); err != nil {
		t.Fatal(err)
	}
	if got, err := ResolvePath(relative); err != nil || got != target {
		t.Fatalf("relative dangling link = %q, %v", got, err)
	}
	loop := filepath.Join(dir, "loop")
	if err := os.Symlink(loop, loop); err != nil {
		t.Fatal(err)
	}
	if _, err := ResolvePath(loop); err == nil {
		t.Fatal("symlink loop accepted")
	}
}

func TestToolPathPreservesSymlinkDotDot(t *testing.T) {
	dir := t.TempDir()
	old := FrontendCwd()
	SetFrontendCwd(dir)
	t.Cleanup(func() { SetFrontendCwd(old) })
	t.Setenv("HOME", dir)
	want := dir + "/link/../file"
	for _, p := range []string{"link/../file", "~/link/../file", want} {
		if got := ToolPath(p); got != want {
			t.Errorf("ToolPath(%q) = %q; want %q", p, got, want)
		}
	}
}
