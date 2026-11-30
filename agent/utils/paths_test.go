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

func TestScratchPath(t *testing.T) {
	// No session cache dir (a one-shot `yap send`): paths pass through.
	SetCacheBase("")
	for _, p := range []string{"/tmp", "/tmp/x.json"} {
		if got := ScratchPath(p); got != p {
			t.Fatalf("no session: ScratchPath(%q)=%q", p, got)
		}
	}

	dir := t.TempDir()
	SetCacheBase(dir)
	defer SetCacheBase("")
	tmp := filepath.Join(dir, "tmp")

	// /tmp and everything under it resolve to the session temp dir, which is
	// created so a later write has a parent.
	for _, tc := range []struct{ in, want string }{
		{"/tmp", tmp},
		{"/tmp/x.json", filepath.Join(tmp, "x.json")},
		{"/tmp/a/b", filepath.Join(tmp, "a", "b")},
		// Only /tmp itself and paths under it: a lookalike prefix is not mapped.
		{"/tmpfoo/x", "/tmpfoo/x"},
		{"/var/tmp/x", "/var/tmp/x"},
		{"", ""},
	} {
		if got := ScratchPath(tc.in); got != tc.want {
			t.Errorf("ScratchPath(%q)=%q want %q", tc.in, got, tc.want)
		}
	}
	if st, err := os.Stat(tmp); err != nil || !st.IsDir() {
		t.Fatalf("session temp dir not created: %v", err)
	}

	// ToolPath applies the same mapping, so write/edit and the writable-path
	// guard agree on the target.
	if got, want := ToolPath("/tmp/x.json"), filepath.Join(tmp, "x.json"); got != want {
		t.Fatalf("ToolPath: got %q want %q", got, want)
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
