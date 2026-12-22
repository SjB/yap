package tools

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"boers.email/yap/agent/document"
	"boers.email/yap/agent/utils"
	"boers.email/yap/agent/wire"
)

func writeSession(t *testing.T, root, rel, body string) string {
	t.Helper()
	sdir := filepath.Join(root, rel)
	if err := os.MkdirAll(sdir, 0o755); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(sdir, "session.md")
	if err := os.WriteFile(p, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestSessionsList(t *testing.T) {
	dir := t.TempDir()
	utils.SetSessionsRoot(dir)
	defer utils.SetSessionsRoot("")

	writeSession(t, dir, "proj/26-10/01-12.00.00",
		"---\ndescription: Fix the winbar\nmodel: deepseek-flash\nturns: 3\n---\n\n# @system\nhi\n# @user\nplease\n# @assistant\ndone\n")
	writeSession(t, dir, "proj/26-10/02-12.00.00",
		"---\ndescription: Session picker labels\n---\n\n# @user\nx\n")

	r, _, err := run(t, "sessions", `{"action":"list"}`)
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	if !strings.Contains(r, "Fix the winbar") || !strings.Contains(r, "Session picker labels") {
		t.Fatalf("list missing descriptions: %q", r)
	}
	if !strings.Contains(r, "session.md") || !strings.Contains(r, "cwd=proj") {
		t.Fatalf("list missing path/cwd: %q", r)
	}

	// scope to one project excludes the other
	r, _, err = run(t, "sessions", `{"action":"list","path":"`+dir+`/proj"}`)
	if err != nil {
		t.Fatalf("scoped list: %v", err)
	}
	if !strings.Contains(r, "Fix the winbar") || !strings.Contains(r, "Session picker labels") {
		t.Fatalf("scoped list should still contain both sessions: %q", r)
	}

	// scoping by a project cwd resolves its slug subdirectory under the root
	cwd := "/opt/code/yap"
	writeSession(t, dir, "-opt-code-yap/26-10/03-12.00.00",
		"---\ndescription: Cwd scoped session\n---\n\n# @user\nx\n")
	r, _, err = run(t, "sessions", `{"action":"list","path":"`+cwd+`"}`)
	if err != nil {
		t.Fatalf("cwd-scoped list: %v", err)
	}
	if !strings.Contains(r, "Cwd scoped session") || strings.Contains(r, "Fix the winbar") {
		t.Fatalf("cwd-scoped list should keep only the slug project: %q", r)
	}

	// filter narrows by substring
	r, _, err = run(t, "sessions", `{"action":"list","filter":"winbar"}`)
	if err != nil {
		t.Fatalf("filtered list: %v", err)
	}
	if !strings.Contains(r, "Fix the winbar") || strings.Contains(r, "Session picker labels") {
		t.Fatalf("filter should keep only the match: %q", r)
	}

	// since/until filter by modification time
	oldPath := filepath.Join(dir, "proj/26-10/02-12.00.00/session.md")
	past := time.Now().Add(-72 * time.Hour)
	if err := os.Chtimes(oldPath, past, past); err != nil {
		t.Fatal(err)
	}
	since := time.Now().Add(-24 * time.Hour).Format("2006-01-02")
	r, _, err = run(t, "sessions", `{"action":"list","since":"`+since+`"}`)
	if err != nil {
		t.Fatalf("since list: %v", err)
	}
	if !strings.Contains(r, "Fix the winbar") || strings.Contains(r, "Session picker labels") {
		t.Fatalf("since should drop the older session: %q", r)
	}
	r, _, err = run(t, "sessions", `{"action":"list","until":"`+since+`"}`)
	if err != nil {
		t.Fatalf("until list: %v", err)
	}
	if strings.Contains(r, "Fix the winbar") || !strings.Contains(r, "Session picker labels") {
		t.Fatalf("until should drop the newer session: %q", r)
	}

	if _, _, err := run(t, "sessions", `{"action":"list","since":"not-a-date"}`); err == nil || !strings.Contains(err.Error(), "not a date") {
		t.Fatalf("bad since: %v", err)
	}
}

func TestSessionsSearch(t *testing.T) {
	dir := t.TempDir()
	utils.SetSessionsRoot(dir)
	defer utils.SetSessionsRoot("")

	writeSession(t, dir, "proj/26-10/01-12.00.00", "---\ndescription: x\n---\n\n# @user\nneedle here\n")
	// assets/ holds a copy of another session and must be excluded.
	writeSession(t, dir, "proj/26-10/01-12.00.00/assets/backup", "---\n---\n\nneedle copy\n")

	r, _, err := run(t, "sessions", `{"action":"search","pattern":"needle"}`)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	if !strings.Contains(r, "needle here") {
		t.Fatalf("search missing match: %q", r)
	}
	if strings.Contains(r, "needle copy") {
		t.Fatalf("search leaked assets copy: %q", r)
	}
	if _, _, err := run(t, "sessions", `{"action":"search","pattern":"   "}`); err == nil || !strings.Contains(err.Error(), "empty pattern") {
		t.Fatalf("blank pattern: %v", err)
	}
}

func TestSessionsRead(t *testing.T) {
	dir := t.TempDir()
	utils.SetSessionsRoot(dir)
	defer utils.SetSessionsRoot("")

	p := writeSession(t, dir, "proj/26-10/01-12.00.00",
		"---\ndescription: Winbar fix\nturns: 1\n---\n\n# @system\nrule one\nrule two\nrule three\n\n# @user\nhello world\n# @assistant\n<!-- yap:thinking\nsecret thinking\n-->\n\nFixed it.\n<!-- yap:tool {\"id\":\"c1\",\"name\":\"edit\",\"arguments\":{}} -->\nok\n<!-- /yap:tool -->\n")

	r, _, err := run(t, "sessions", `{"action":"read","path":"`+p+`"}`)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	for _, want := range []string{"Winbar fix", "hello world", "Fixed it.", "@user", "@assistant"} {
		if !strings.Contains(r, want) {
			t.Fatalf("read missing %q: %q", want, r)
		}
	}
	for _, unwanted := range []string{"[tool:", "yap:tool", "\nok\n"} {
		if strings.Contains(r, unwanted) {
			t.Fatalf("tool call leaked into read: %q", r)
		}
	}
	if strings.Contains(r, "secret thinking") {
		t.Fatalf("thinking leaked into read: %q", r)
	}

	// The system body is skipped by default, including its first line.
	if !strings.Contains(r, "[system message skipped") {
		t.Fatalf("read should mark the system message skipped: %q", r)
	}
	if strings.Contains(r, "rule one") || strings.Contains(r, "rule three") {
		t.Fatalf("system body leaked into default read: %q", r)
	}

	// include_system restores the system prose.
	r, _, err = run(t, "sessions", `{"action":"read","path":"`+p+`","include_system":true}`)
	if err != nil {
		t.Fatalf("read with system: %v", err)
	}
	if !strings.Contains(r, "rule three") {
		t.Fatalf("include_system did not include system prose: %q", r)
	}
	if strings.Contains(r, "[system message skipped") {
		t.Fatalf("include_system should not mark system skipped: %q", r)
	}

	// reading a directory resolves its transcript
	r, _, err = run(t, "sessions", `{"action":"read","path":"`+filepath.Dir(p)+`"}`)
	if err != nil || !strings.Contains(r, "hello world") {
		t.Fatalf("read via dir: %q %v", r, err)
	}

	// External transcript files remain readable (and are still covered by the gate).
	external := filepath.Join(t.TempDir(), "external.md")
	if err := os.WriteFile(external, []byte("# @user\nexternal transcript\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	r, _, err = run(t, "sessions", `{"action":"read","path":"`+external+`"}`)
	if err != nil || !strings.Contains(r, "external transcript") {
		t.Fatalf("read external transcript: %q %v", r, err)
	}

	// Paging does not repeat the outline.
	r, _, err = run(t, "sessions", `{"action":"read","path":"`+p+`","start":2,"count":1}`)
	if err != nil {
		t.Fatalf("paged read: %v", err)
	}
	if strings.Contains(r, "### [3] @assistant") {
		t.Fatalf("paged read leaked message 3 prose: %q", r)
	}
	if !strings.Contains(r, "### [2] @user") {
		t.Fatalf("paged read missing message 2 prose: %q", r)
	}
}

func TestSessionsReadSecretPathGate(t *testing.T) {
	root := t.TempDir()
	utils.SetSessionsRoot(root)
	defer utils.SetSessionsRoot("")

	cases := []string{"~/.ssh/id_ed25519", "/etc/ssh/ssh_config"}
	if home, err := os.UserHomeDir(); err == nil {
		if rel, err := filepath.Rel(root, filepath.Join(home, ".ssh", "id_ed25519")); err == nil {
			cases = append(cases, rel) // relative traversal is resolved from sessions root
		}
	}
	link := filepath.Join(root, "outside-link")
	if err := os.Symlink("/etc/ssh", link); err == nil {
		cases = append(cases, link)
	}
	for _, p := range cases {
		args, _ := json.Marshal(map[string]string{"action": "read", "path": p})
		if reason := Match("sessions", args); reason != "reads a secret path" {
			t.Errorf("sessions read %q: reason=%q", p, reason)
		}
	}
	if reason := Match("sessions", json.RawMessage(`{"action":"list","path":"~/.ssh"}`)); reason != "" {
		t.Fatalf("list should not use read gate: %q", reason)
	}
}

func TestSessionsErrors(t *testing.T) {
	utils.SetSessionsRoot("")
	if _, _, err := run(t, "sessions", `{"action":"list"}`); err == nil || !strings.Contains(err.Error(), "sessions root") {
		t.Fatalf("no root: %v", err)
	}
	if _, _, err := run(t, "sessions", `{"action":"bogus"}`); err == nil || !strings.Contains(err.Error(), "unknown action") {
		t.Fatalf("bogus action: %v", err)
	}
	if _, _, err := run(t, "sessions", `{"action":"read"}`); err == nil || !strings.Contains(err.Error(), "needs a path") {
		t.Fatalf("read without path: %v", err)
	}
}

func TestSessionsSearchProseAndScope(t *testing.T) {
	root := t.TempDir()
	utils.SetSessionsRoot(root)
	defer utils.SetSessionsRoot("")
	p := writeSession(t, root, "-work-app/26-12/01", `---
description: hiddenneedle title
---
# @system
hiddenneedle instructions
# @user
We decided to use naïve caching.
# @assistant
<!-- yap:thinking
hiddenneedle reasoning
-->
<!-- yap:tool {"id":"c1","name":"hiddenneedle","arguments":{}} -->
hiddenneedle output
<!-- /yap:tool -->
Use naïve caching until the benchmark is ready.
`)
	other := writeSession(t, root, "-work-other/26-12/01", "# @user\nnaïve caching elsewhere\n")
	writeSession(t, root, "-work-app/26-12/01/assets/copy", "# @user\nhiddenneedle copy\n")
	for _, scope := range []string{"/work/app", filepath.Dir(p), p} {
		r, _, err := run(t, "sessions", `{"action":"search","pattern":"(?i)NAÏVE","path":"`+scope+`"}`)
		if err != nil {
			t.Fatal(err)
		}
		for _, want := range []string{p, "message 2 @user (line 6)", "message 3 @assistant", "naïve caching"} {
			if !strings.Contains(r, want) {
				t.Fatalf("scope %s missing %s: %s", scope, want, r)
			}
		}
		if strings.Contains(r, other) {
			t.Fatalf("scope leaked other project: %s", r)
		}
	}
	r, _, err := run(t, "sessions", `{"action":"search","pattern":"hiddenneedle"}`)
	if err != nil || r != "(no matches)" {
		t.Fatalf("non-prose leaked: %s %v", r, err)
	}
	r, _, err = run(t, "sessions", `{"action":"search","pattern":"naïve"}`)
	if err != nil || !strings.Contains(r, other) {
		t.Fatalf("global search: %s %v", r, err)
	}
	utils.SetFrontendCwd("/work/app")
	defer utils.SetFrontendCwd("")
	r, _, err = run(t, "sessions", `{"action":"search","pattern":"naïve"}`)
	if err != nil || strings.Contains(r, other) || !strings.Contains(r, p) {
		t.Fatalf("default project scope: %s %v", r, err)
	}
	r, _, err = run(t, "sessions", `{"action":"search","pattern":"naïve","path":"`+root+`"}`)
	if err != nil || !strings.Contains(r, other) {
		t.Fatalf("explicit global scope: %s %v", r, err)
	}
	if _, _, err = run(t, "sessions", `{"action":"search","pattern":"["}`); err == nil {
		t.Fatal("invalid regex accepted")
	}
}

func TestSessionsSearchLimits(t *testing.T) {
	root := t.TempDir()
	utils.SetSessionsRoot(root)
	defer utils.SetSessionsRoot("")
	var newest string
	for i := 0; i < 22; i++ {
		body := "# @user\nneedle first\n# @assistant\nneedle second\n# @user\nneedle third\n# @assistant\nneedle fourth\n"
		p := writeSession(t, root, fmt.Sprintf("proj/26-12/%02d", i), body)
		stamp := time.Date(2026, 12, 1, i, 0, 0, 0, time.UTC)
		if err := os.Chtimes(p, stamp, stamp); err != nil {
			t.Fatal(err)
		}
		newest = p
	}
	for _, tc := range []struct{ limit, want int }{{0, 5}, {1, 1}, {100, 20}} {
		r, _, err := run(t, "sessions", fmt.Sprintf(`{"action":"search","pattern":"needle","limit":%d}`, tc.limit))
		if err != nil {
			t.Fatal(err)
		}
		if got := strings.Count(r, "session.md"); got != tc.want {
			t.Fatalf("limit %d: got %d: %s", tc.limit, got, r)
		}
		if !strings.Contains(r, newest) || strings.Contains(r, "message 4") || !strings.Contains(r, "more matching sessions") {
			t.Fatalf("search bounds/order: %s", r)
		}
	}
}

func TestSessionsReadWindowAndOutline(t *testing.T) {
	root := t.TempDir()
	utils.SetSessionsRoot(root)
	defer utils.SetSessionsRoot("")
	var body strings.Builder
	body.WriteString("# @system\nprivate rules\n")
	for i := 2; i <= 65; i++ {
		fmt.Fprintf(&body, "# @user\nmessage body %d\n", i)
	}
	p := writeSession(t, root, "proj/session", body.String())
	read := func(args string) string {
		t.Helper()
		r, _, err := run(t, "sessions", `{"action":"read","path":"`+p+`"`+args+`}`)
		if err != nil {
			t.Fatal(err)
		}
		return r
	}
	r := read("")
	if strings.Count(r, "### [") != 7 || !strings.Contains(r, "Next: start=8 count=7") || strings.Contains(r, "private rules") || strings.Contains(r, "## outline") {
		t.Fatalf("default bounds: %s", r)
	}
	r = read(`,"around":30`)
	if !strings.Contains(r, "### [27]") || !strings.Contains(r, "### [33]") || strings.Contains(r, "### [34]") {
		t.Fatalf("centered read: %s", r)
	}
	r = read(`,"around":65`)
	if !strings.Contains(r, "### [65]") || strings.Contains(r, "Next:") {
		t.Fatalf("last window: %s", r)
	}
	r = read(`,"count":1000`)
	if strings.Count(r, "### [") != 50 {
		t.Fatalf("count not capped: %s", r)
	}
	r = read(`,"outline_only":true`)
	if !strings.Contains(r, "50. @user") || strings.Contains(r, "### [") || strings.Contains(r, "private rules") {
		t.Fatalf("outline: %s", r)
	}
	r = read(`,"outline_only":true,"start":51`)
	if !strings.Contains(r, "65. @user") || strings.Contains(r, "50. @user") {
		t.Fatalf("outline paging: %s", r)
	}
	r = read(`,"outline_only":true,"include_system":true`)
	if !strings.Contains(r, "private rules") {
		t.Fatalf("explicit system outline: %s", r)
	}
	for _, args := range []string{`,"around":66`, `,"around":-1`, `,"around":2,"start":1`} {
		if _, _, err := run(t, "sessions", `{"action":"read","path":"`+p+`"`+args+`}`); err == nil {
			t.Fatalf("invalid window accepted: %s", args)
		}
	}
}

func TestSessionsSearchCancelled(t *testing.T) {
	utils.SetSessionsRoot(t.TempDir())
	defer utils.SetSessionsRoot("")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	wire.SetTurnContext(ctx)
	defer wire.SetTurnContext(nil)
	_, _, err := searchSessions(&sessionsArgs{Pattern: "needle"})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled search: %v", err)
	}
}

func BenchmarkSessionsLongMessage(b *testing.B) {
	doc := document.Parse("# @user\n" + strings.Repeat("long multiline conversation prose\n", 10000))
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		readMessages(doc)
	}
}

func TestSessionsEventMetadata(t *testing.T) {
	root := t.TempDir()
	utils.SetSessionsRoot(root)
	defer utils.SetSessionsRoot("")
	p := writeSession(t, root, "proj/events", "# @assistant\n"+
		`<!-- yap:event {"type":"hidden_single_event"} -->`+"\n"+
		"Visible answer.\n<!-- yap:events [\n"+
		`  {"type":"hidden_bundled_event"}`+"\n] -->\n"+
		"```html\n"+`<!-- yap:event {"type":"literal_example"} -->`+"\n```\n"+
		"# @user\nFollow-up question.\n")
	for _, args := range []string{"", `,"outline_only":true`} {
		r, _, err := run(t, "sessions", `{"action":"read","path":"`+p+`"`+args+`}`)
		if err != nil {
			t.Fatal(err)
		}
		if strings.Contains(r, "hidden_single_event") || strings.Contains(r, "hidden_bundled_event") {
			t.Fatalf("metadata leaked: %s", r)
		}
		if !strings.Contains(r, "Visible answer.") || !strings.Contains(r, "Follow-up question.") {
			t.Fatalf("prose lost: %s", r)
		}
		if args == "" && !strings.Contains(r, "literal_example") {
			t.Fatalf("fenced example lost: %s", r)
		}
	}
	r, _, err := run(t, "sessions", `{"action":"search","path":"`+p+`","pattern":"hidden_single_event|hidden_bundled_event"}`)
	if err != nil || r != "(no matches)" {
		t.Fatalf("metadata search: %s %v", r, err)
	}
	r, _, err = run(t, "sessions", `{"action":"search","path":"`+p+`","pattern":"literal_example"}`)
	if err != nil || !strings.Contains(r, "literal_example") {
		t.Fatalf("fenced example search: %s %v", r, err)
	}
}
