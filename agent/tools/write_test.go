package tools

import (
	"encoding/json"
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

func TestWriteSymlinkAuthorizationAndExecution(t *testing.T) {
	project, outside := t.TempDir(), t.TempDir()
	old := utils.FrontendCwd()
	utils.SetFrontendCwd(project)
	t.Cleanup(func() { utils.SetFrontendCwd(old) })
	// This target is only inspected by the gate; never write outside test dirs.
	dangling := filepath.Join(project, "external")
	if err := os.Symlink("/etc/yap-test-missing-target", dangling); err != nil {
		t.Fatal(err)
	}
	for _, tool := range []string{"write", "edit"} {
		args, _ := json.Marshal(map[string]string{"path": dangling})
		if got := Match(tool, args); got != tool+" target outside allowed write paths (pre-run)" {
			t.Errorf("%s dangling gate: %q", tool, got)
		}
	}
	// An absolute link followed by .. must be checked and opened with the
	// same kernel path semantics. The safe target below is entirely temporary.
	nested := filepath.Join(outside, "nested")
	if err := os.Mkdir(nested, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(project, "link")
	if err := os.Symlink(nested, link); err != nil {
		t.Fatal(err)
	}
	path := link + "/../result"
	args, _ := json.Marshal(map[string]string{"path": path, "content": "written"})
	if _, _, err := run(t, "write", string(args)); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(filepath.Join(outside, "result")); err != nil || string(data) != "written" {
		t.Fatalf("resolved write: %q, %v", data, err)
	}
	if _, err := os.Stat(filepath.Join(project, "result")); !os.IsNotExist(err) {
		t.Fatalf("lexically cleaned path touched: %v", err)
	}
	externalParent := filepath.Join(project, "external-parent")
	if err := os.Symlink("/etc/ssh", externalParent); err != nil {
		t.Fatal(err)
	}
	for _, tool := range []string{"write", "edit"} {
		args, _ := json.Marshal(map[string]string{"path": externalParent + "/../yap-test-missing-target"})
		if got := Match(tool, args); got != tool+" target outside allowed write paths (pre-run)" {
			t.Errorf("%s symlink/.. gate: %q", tool, got)
		}
	}
	// Follow a dangling leaf during an approved write in temporary storage.
	leaf := filepath.Join(project, "leaf")
	target := filepath.Join(outside, "created")
	if err := os.Symlink(target, leaf); err != nil {
		t.Fatal(err)
	}
	args, _ = json.Marshal(map[string]string{"path": leaf, "content": "created"})
	if _, _, err := run(t, "write", string(args)); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(target); err != nil || string(data) != "created" {
		t.Fatalf("dangling write: %q, %v", data, err)
	}
	// Parent creation must follow the same destination, not filepath.Dir's
	// lexical cleaning of the original symlink/.. argument.
	args, _ = json.Marshal(map[string]string{"path": link + "/../new-parent/file", "content": "parent-created"})
	if _, _, err := run(t, "write", string(args)); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(filepath.Join(outside, "new-parent", "file")); err != nil || string(data) != "parent-created" {
		t.Fatalf("resolved parent creation: %q, %v", data, err)
	}
	if _, err := os.Stat(filepath.Join(project, "new-parent")); !os.IsNotExist(err) {
		t.Fatalf("lexically cleaned parent created: %v", err)
	}
}

func TestFileToolsSecretSymlinkComponents(t *testing.T) {
	dir := t.TempDir()
	link := filepath.Join(dir, "secret")
	if err := os.Symlink("/run/agenix.d/yap-missing-dir", link); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{link, link + "/../yap-missing-file"} {
		for _, tool := range []string{"read", "write", "edit"} {
			args, _ := json.Marshal(map[string]string{"path": path})
			want := map[string]string{"read": "reads", "write": "writes", "edit": "edits"}[tool] + " a secret path"
			if got := Match(tool, args); got != want {
				t.Errorf("%s %q gate: %q, want %q", tool, path, got, want)
			}
		}
	}
}
