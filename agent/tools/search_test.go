package tools

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"

	"boers.email/yap/agent/utils"
)

func TestTruncateHead(t *testing.T) {
	lines := make([]string, 2001)
	for i := range lines {
		lines[i] = "x"
	}
	out, truncated := truncateHead(strings.Join(lines, "\n"))
	if !truncated {
		t.Fatal("expected truncation")
	}
	if strings.Count(out, "\n") != 1999 {
		t.Fatalf("expected 2000 lines, got %d", strings.Count(out, "\n")+1)
	}

	// under the limit: unchanged, not truncated
	short, truncated := truncateHead("a\nb\nc")
	if truncated || short != "a\nb\nc" {
		t.Fatalf("short input changed: %q %v", short, truncated)
	}
}

func TestSearchAndGlob(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	needle := filepath.Join(dir, "a.go")
	if err := os.WriteFile(needle, []byte("func main() { fmt.Println(\"needle\") }\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	r, _, err := run(t, "search", `{"pattern":"needle","path":"`+dir+`"}`)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	if !strings.Contains(r, "a.go:1:") || !strings.Contains(r, "needle") {
		t.Fatalf("search result: %q", r)
	}

	g, _, err := run(t, "glob", `{"pattern":"**/*.go","path":"`+dir+`"}`)
	if err != nil {
		t.Fatalf("glob: %v", err)
	}
	if !strings.Contains(g, "a.go") {
		t.Fatalf("glob result: %q", g)
	}
}

func TestSearchFlags(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	content := "Foo one\nbar two\nfoo three\nbaz four\nfoo five\n"
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}

	// case-insensitive matches all three "foo" lines
	r, _, err := run(t, "search", `{"pattern":"foo","path":"`+dir+`","case_insensitive":true}`)
	if err != nil || !strings.Contains(r, "Foo one") || !strings.Contains(r, "foo three") || !strings.Contains(r, "foo five") {
		t.Fatalf("case_insensitive: %q %v", r, err)
	}

	// invert returns only the non-matching lines
	r, _, err = run(t, "search", `{"pattern":"foo","path":"`+dir+`","invert":true}`)
	if err != nil || !strings.Contains(r, "bar two") || !strings.Contains(r, "baz four") || strings.Contains(r, "three") || strings.Contains(r, "five") {
		t.Fatalf("invert: %q %v", r, err)
	}

	// files_with_matches prints paths only
	r, _, err = run(t, "search", `{"pattern":"foo","path":"`+dir+`","files_with_matches":true}`)
	if err != nil || !strings.Contains(r, "a.txt") || strings.Contains(r, ":1:") {
		t.Fatalf("files_with_matches: %q %v", r, err)
	}

	// context shows the surrounding lines
	r, _, err = run(t, "search", `{"pattern":"bar two","path":"`+dir+`","context":1}`)
	if err != nil || !strings.Contains(r, "Foo one") || !strings.Contains(r, "foo three") {
		t.Fatalf("context: %q %v", r, err)
	}

	// count returns the per-file tally, not capped by max_count
	r, _, err = run(t, "search", `{"pattern":"foo","path":"`+dir+`","count":true,"case_insensitive":true}`)
	if err != nil || !strings.Contains(r, "a.txt:3") {
		t.Fatalf("count: %q %v", r, err)
	}
}

func TestSearchNoMatches(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	r, _, err := run(t, "search", `{"pattern":"definitely-not-here-xyz","path":"`+dir+`"}`)
	if err != nil || r != "(no matches)" {
		t.Fatalf("no matches: %q %v", r, err)
	}
}

func TestSearchValidRustRegexNotRewritten(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.go"), []byte("func (t *Tool) Run(args []byte) {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// `\(` and `\)` are valid Rust-regex escapes for a literal paren. The
	// raw pattern must be used verbatim, not rewritten into an unbalanced
	// group and silently dropped.
	r, _, err := run(t, "search", `{"pattern":"func \\(.*\\) Run\\(","path":"`+dir+`"}`)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	if !strings.Contains(r, "func (t *Tool) Run(") {
		t.Fatalf("escaped-paren pattern did not match: %q", r)
	}
	if strings.Contains(r, "translated") || strings.Contains(r, "literal search") {
		t.Fatalf("raw pattern was rewritten: %q", r)
	}
}

// pcre2Available reports whether rg was built with --pcre2 support, so tests
// that depend on the PCRE2 retry can skip instead of failing on a build
// without it.
func pcre2Available() bool {
	if _, err := exec.LookPath("rg"); err != nil {
		return false
	}
	dir, err := os.MkdirTemp("", "rgpcre2")
	if err != nil {
		return false
	}
	defer os.RemoveAll(dir)
	if err := os.WriteFile(filepath.Join(dir, "a"), []byte("x\n"), 0o644); err != nil {
		return false
	}
	out, err := exec.Command("rg", "--pcre2", "--", "x", dir).CombinedOutput()
	if err == nil {
		return true
	}
	return !strings.Contains(string(out), "PCRE2 is not available")
}

func TestSearchPcre2Lookaround(t *testing.T) {
	if !pcre2Available() {
		t.Skip("rg built without --pcre2")
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("foo bar\nfoo baz\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// `foo(?= bar)` is lookahead, which ripgrep's default Rust-regex engine
	// rejects; the ladder must retry with --pcre2 and match only "foo bar".
	r, _, err := run(t, "search", `{"pattern":"foo(?= bar)","path":"`+dir+`"}`)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	if !strings.Contains(r, "foo bar") || strings.Contains(r, "foo baz") {
		t.Fatalf("lookahead not matched via pcre2: %q", r)
	}
	if !strings.Contains(r, "[pcre2:") {
		t.Fatalf("missing pcre2 note: %q", r)
	}
}

func TestSearchUnparseableNoLiteralMatchErrors(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("nothing here\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// An unparseable pattern with no literal match must surface the parse
	// error rather than report a misleading empty result.
	_, _, err := run(t, "search", `{"pattern":"(?:stop(","path":"`+dir+`"}`)
	if err == nil {
		t.Fatal("expected an error for an unparseable pattern with no literal match")
	}
	if !strings.Contains(err.Error(), "pattern did not parse") || !strings.Contains(err.Error(), "regex parse error") {
		t.Fatalf("error should carry the parse failure: %q", err)
	}
}

func TestVimToPCRE(t *testing.T) {
	cases := []struct{ in, want string }{
		{"plain pattern", "plain pattern"},
		{`foo\(bar\|baz\)`, `foo(bar|baz)`},
		{`\<word\>`, `\bword\b`},
		{`a\+b`, `a+b`},
		{`\%(ab\)`, `(?:ab)`},
		{`\d{2}`, `\d{2}`}, // no Vim escape: untouched
	}
	for _, c := range cases {
		if got := vimToPCRE(c.in); got != c.want {
			t.Fatalf("vimToPCRE(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

func TestLuaToPCRE(t *testing.T) {
	cases := []struct{ in, want string }{
		{"plain pattern", "plain pattern"},
		{`append_text%(`, `append_text\(`},
		{`%s+`, `\s+`},
		{`%d%d%d`, `[0-9][0-9][0-9]`},
		{`50%%`, `50%`},
		{`foo\(bar`, `foo\(bar`}, // Vim escape, not Lua: untouched here
		{`\d{2}`, `\d{2}`},       // no Lua escape: untouched
	}
	for _, c := range cases {
		if got := luaToPCRE(c.in); got != c.want {
			t.Fatalf("luaToPCRE(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

func TestSearchVimEscapesTranslated(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("foo bar\nfoo baz\nfoo qux\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Vim alternation `\|` parses as a literal pipe in Rust regex, so the raw
	// attempt finds nothing; the ladder must then retry the Vim reading.
	r, _, err := run(t, "search", `{"pattern":"bar\\|baz","path":"`+dir+`"}`)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	if !strings.Contains(r, "foo bar") || !strings.Contains(r, "foo baz") || strings.Contains(r, "foo qux") {
		t.Fatalf("vim alternation not translated: %q", r)
	}
	if !strings.Contains(r, "[translated Vim escapes:") {
		t.Fatalf("missing Vim-translation note: %q", r)
	}
}

func TestSearchLuaEscapesTranslated(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("fn append_text()\nfn other\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Lua `%(` escapes a literal paren; it must match `append_text(`.
	r, _, err := run(t, "search", `{"pattern":"append_text%(","path":"`+dir+`"}`)
	if err != nil {
		t.Fatalf("search: %v", err)
	}
	if !strings.Contains(r, "append_text()") {
		t.Fatalf("lua paren escape not translated: %q", r)
	}
}

func TestSearchUnparseableFallsBackToLiteral(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	// The line literally contains the unparseable text, so the literal
	// fallback finds it.
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("ref: (?:stop(\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// `(?:stop(` has an unclosed group: not a valid regex. The tool must not
	// error; it must fall back to a literal search and flag it.
	r, _, err := run(t, "search", `{"pattern":"(?:stop(","path":"`+dir+`"}`)
	if err != nil {
		t.Fatalf("search should not error, got: %v", err)
	}
	if !strings.Contains(r, "literal search") || !strings.Contains(r, "(?:stop(") {
		t.Fatalf("literal fallback missing: %q", r)
	}
}

// `path` can point anywhere, so searching a secret directory must hit the
// same secret-path rule read does (approvable, not silently searched).
func TestSearchSecretPathRule(t *testing.T) {
	if reason := Match("search", json.RawMessage(`{"pattern":"x","path":"~/.ssh"}`)); reason != "searches a secret path" {
		t.Fatalf("~/.ssh: reason=%q", reason)
	}
	if reason := Match("search", json.RawMessage(`{"pattern":"x","path":"/run/agenix.d"}`)); reason != "searches a secret path" {
		t.Fatalf("agenix: reason=%q", reason)
	}
	if reason := Match("search", json.RawMessage(`{"pattern":"x","path":"/tmp"}`)); reason != "" {
		t.Fatalf("non-secret path: reason=%q", reason)
	}
}

func TestTruncateBytesKeepsRuneBoundaryAndNotice(t *testing.T) {
	got := utils.CapNotice("日abc", 2, "\n[cut]")
	if got != "\n[cut]" || !utf8.ValidString(got) {
		t.Fatalf("truncation split a rune: %q", got)
	}
	if got := utils.CapNotice("日abc", 6, "\n[cut]"); got != "日abc" {
		t.Fatalf("short input changed: %q", got)
	}
}

// The byte cap must not split a multi-byte character: half a rune in a tool
// result makes Neovim read the transcript back as latin1 and re-encode it.
func TestCapBytesKeepsRuneBoundary(t *testing.T) {
	s := strings.Repeat("日", 10) // 30 bytes, 3 bytes per rune
	got := utils.Cap(s, 5)
	if len(got) > 5 {
		t.Fatalf("Cap returned %d bytes, want <= 5", len(got))
	}
	if !utf8.ValidString(got) || got != "日" {
		t.Fatalf("Cap split a rune: %q", got)
	}
	if utils.Cap("abc", 5) != "abc" {
		t.Fatal("Cap should pass short input through")
	}
}

// runRG is the one ripgrep runner behind search, glob and the sessions tool:
// the no-match answer, the head cap with the caller's notice, and the labeled
// error are shared.
func TestRunRG(t *testing.T) {
	if _, err := exec.LookPath("rg"); err != nil {
		t.Skip("rg not available")
	}
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.txt"), []byte("needle\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	opts := rgOpts{label: "rg", timeout: "rg timed out", notice: "\n[cut]"}

	// A match comes back as text, without the trailing newline.
	got, err := runRG([]string{"--line-number", "--no-heading", "--color", "never", "--", "needle", dir}, opts)
	if err != nil {
		t.Fatalf("match: %v", err)
	}
	if !strings.HasSuffix(got, "a.txt:1:needle") {
		t.Fatalf("match text: %q", got)
	}

	// No match: rg's exit code 1 becomes the shared answer, not an error.
	if got, err := runRG([]string{"--", "absent-needle", dir}, opts); err != nil || got != noMatches {
		t.Fatalf("no match: %q, %v", got, err)
	}

	// Truncated output carries the caller's own notice.
	var many strings.Builder
	for i := 0; i < 2100; i++ {
		many.WriteString("hit\n")
	}
	if err := os.WriteFile(filepath.Join(dir, "many.txt"), []byte(many.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	got, err = runRG([]string{"--line-number", "--no-heading", "--color", "never", "--", "hit", dir}, opts)
	if err != nil {
		t.Fatalf("truncated: %v", err)
	}
	if !strings.HasSuffix(got, "\n[cut]") {
		t.Fatalf("missing notice: %q", got[len(got)-40:])
	}

	// A bad pattern is an error that names the invocation; a combined run
	// carries rg's diagnostics plus the caller's hint.
	combined := rgOpts{label: "rg --files", timeout: "rg --files timed out", combined: true, hint: "(use ( not %()"}
	_, err = runRG([]string{"--", "(", dir}, combined)
	if err == nil {
		t.Fatal("bad pattern: expected an error")
	}
	if msg := err.Error(); !strings.HasPrefix(msg, "rg --files: ") || !strings.HasSuffix(msg, "(use ( not %()") {
		t.Fatalf("bad pattern message: %q", msg)
	}
}
