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

// `/tmp` names the session temp dir for every tool: bash's sandbox binds it
// there, so write and read must land in the same place instead of the host's
// /tmp, where no later bash call would find them.
func TestWriteTempIsSessionTemp(t *testing.T) {
	cache := t.TempDir()
	utils.SetCacheBase(cache)
	defer utils.SetCacheBase("")

	if _, _, err := run(t, "write", `{"path":"/tmp/yap-shared-scratch.txt","content":"hi"}`); err != nil {
		t.Fatalf("write: %v", err)
	}
	shared := filepath.Join(cache, "tmp", "yap-shared-scratch.txt")
	if data, err := os.ReadFile(shared); err != nil || string(data) != "hi" {
		t.Fatalf("write did not land in the session temp dir: %q %v", data, err)
	}
	if _, err := os.Stat("/tmp/yap-shared-scratch.txt"); err == nil {
		t.Fatal("write touched the host's /tmp")
	}
	r, _, err := run(t, "read", `{"file_path":"/tmp/yap-shared-scratch.txt"}`)
	if err != nil || !strings.Contains(r, "hi") {
		t.Fatalf("read: %q %v", r, err)
	}
	r, _, err = run(t, "glob", `{"pattern":"yap-shared-scratch.txt","path":"/tmp"}`)
	if err != nil || !strings.Contains(r, "yap-shared-scratch.txt") {
		t.Fatalf("glob: %q %v", r, err)
	}
	r, _, err = run(t, "search", `{"pattern":"hi","path":"/tmp"}`)
	if err != nil || !strings.Contains(r, shared) {
		t.Fatalf("search: %q %v", r, err)
	}
}
