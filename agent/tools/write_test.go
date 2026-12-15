package tools

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"boers.email/yap/agent/utils"
)

func TestWriteCreatesFileAndParents(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "a", "b", "f.txt")

	r, ui, err := run(t, "write", `{"path":"`+p+`","content":"hello world\n"}`)
	if err != nil {
		t.Fatalf("write: %v", err)
	}
	if !strings.Contains(r, "Successfully wrote") {
		t.Fatalf("result: %q", r)
	}
	if ui == "" {
		t.Fatal("expected a unified diff in the ui payload")
	}
	data, err := os.ReadFile(p)
	if err != nil || string(data) != "hello world\n" {
		t.Fatalf("content: %q %v", data, err)
	}
}

func TestWriteOverwrites(t *testing.T) {
	p := filepath.Join(t.TempDir(), "f.txt")
	if _, _, err := run(t, "write", `{"path":"`+p+`","content":"first"}`); err != nil {
		t.Fatal(err)
	}
	if _, _, err := run(t, "write", `{"path":"`+p+`","content":"second"}`); err != nil {
		t.Fatal(err)
	}
	data, _ := os.ReadFile(p)
	if string(data) != "second" {
		t.Fatalf("content: %q", data)
	}
}

// File tools use literal host paths, including /tmp; shared scratch names the
// real session-cache path rather than a sandbox alias.
func TestWriteSessionScratchPath(t *testing.T) {
	cache := t.TempDir()
	utils.SetCacheBase(cache)
	defer utils.SetCacheBase("")
	shared := filepath.Join(utils.SessionTmp(), "scratch.txt")
	if _, _, err := run(t, "write", `{"path":"`+shared+`","content":"hello-scratch"}`); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(shared); err != nil || string(data) != "hello-scratch" {
		t.Fatalf("host path: %q %v", data, err)
	}
	for _, tool := range []struct{ name, args string }{
		{"read", `{"file_path":"` + shared + `"}`},
		{"glob", `{"pattern":"scratch.txt","path":"` + cache + `"}`},
		{"search", `{"pattern":"hello-scratch","path":"` + cache + `"}`},
	} {
		r, _, err := run(t, tool.name, tool.args)
		if err != nil || !strings.Contains(r, "scratch") {
			t.Fatalf("%s: %q %v", tool.name, r, err)
		}
	}
	// An ordinary host-temp path is not redirected into the session cache.
	host := filepath.Join(t.TempDir(), "literal.txt")
	if _, _, err := run(t, "write", `{"path":"`+host+`","content":"literal"}`); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(host); err != nil || string(data) != "literal" {
		t.Fatalf("literal path: %q %v", data, err)
	}
}
