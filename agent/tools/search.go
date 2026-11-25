package tools

import (
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"

	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/utils"
	"boers.email/yap/agent/wire"
)

// The ripgrep runner below is the one shared by search, glob and the sessions
// tool: they differ only in the notice they append and in how their errors
// name the invocation.

// searchTimeout bounds a single ripgrep run (a huge tree or a network
// mount should not hang the agent loop). rg is a single process, so
// CommandContext's kill is enough — no process-group machinery needed.
const searchTimeout = 60 * time.Second

// noMatches is the result text every ripgrep-backed tool returns when there
// is nothing to show. rg's exit code 1 means "no matches" for grep-style runs
// and "no files matched" for --files, and empty output is the same answer.
const noMatches = "(no matches)"

// rgOpts configures runRG. The strings are per-tool because each tool names
// its own invocation to the model, with its own advice about what to narrow.
type rgOpts struct {
	label   string // how errors name the invocation: "rg", "rg --files"
	timeout string // error text when the run exceeds searchTimeout
	notice  string // appended to the text when the output was truncated
	// combined captures stderr as well, so rg's own diagnostics can be
	// reported instead of an opaque exit status.
	combined bool
	// hint is appended to rg's own diagnostics (e.g. search's "use ( not %("
	// note), since a bare rg message rarely tells the model what to fix.
	hint string
}

// runRG runs ripgrep once and applies the shared result policy: a timeout is
// reported with the caller's message, exit code 1 (and empty output) means
// noMatches, the output is stripped of its trailing newline and head-capped
// with truncateHead, and the truncation notice is appended when anything was
// cut. Errors come back already labeled with the caller's invocation name.
func runRG(args []string, o rgOpts) (string, error) {
	// rg is a single process, so CommandContext's kill is enough — no
	// process-group machinery needed.
	ctx, cancel := context.WithTimeout(wire.TurnContext(), searchTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, "rg", args...)
	var out []byte
	var err error
	if o.combined {
		out, err = cmd.CombinedOutput()
	} else {
		out, err = cmd.Output()
	}
	if err != nil {
		if ctx.Err() != nil {
			return "", errors.New(o.timeout)
		}
		if ee, ok := err.(*exec.ExitError); ok && ee.ExitCode() == 1 {
			return noMatches, nil // rg exits 1 on "no matches"
		}
		if o.combined {
			// A combined run has rg's diagnostics in out; surface them with
			// the caller's hint instead of the opaque "exit status 2".
			msg := strings.TrimSpace(string(out))
			if msg == "" {
				msg = err.Error()
			}
			return "", fmt.Errorf("%s: %s", o.label, strings.TrimSpace(msg+" "+o.hint))
		}
		return "", fmt.Errorf("%s: %w", o.label, err)
	}
	text := strings.TrimSuffix(string(out), "\n")
	if text == "" {
		return noMatches, nil
	}
	text, truncated := truncateHead(text)
	if truncated {
		text += o.notice
	}
	return text, nil
}

// searchMaxCount caps matches per file, so one huge file cannot flood
// the result before the overall head-truncation applies.
const searchMaxCount = 200

type searchArgs struct {
	Pattern          string `json:"pattern" jsonschema:"description=regular expression to search for (ripgrep syntax)"`
	Path             string `json:"path,omitempty" jsonschema:"description=file or directory to search (default: current working directory)"`
	Glob             string `json:"glob,omitempty" jsonschema:"description=restrict to files matching this glob (e.g. *.go)"`
	MaxCount         int    `json:"max_count,omitempty" jsonschema:"description=maximum matches per file (default 200)"`
	CaseInsensitive  bool   `json:"case_insensitive,omitempty" jsonschema:"description=match case-insensitively (rg -i)"`
	Invert           bool   `json:"invert,omitempty" jsonschema:"description=return only lines that do NOT match (rg -v)"`
	FilesWithMatches bool   `json:"files_with_matches,omitempty" jsonschema:"description=print only the paths of files with a match (rg -l)"`
	Context          int    `json:"context,omitempty" jsonschema:"description=lines of context before and after each match (rg -C)"`
	Count            bool   `json:"count,omitempty" jsonschema:"description=print only the per-file match count (rg -c)"`
}

func init() {
	Register("search",
		"Search files with ripgrep. Returns matching lines as path:line:content, one per line "+
			"(files_with_matches returns paths only; count returns per-file counts). "+
			"Pattern is a ripgrep (PCRE2) regex — not Vim regex: use `(` not `%(`, `|` not `\\|`. "+
			"Output is truncated to the first 2000 lines / 50KB.",
		func(a *searchArgs) (string, string, error) { return runSearch(a) })
	// `path` can point anywhere; a secret directory is approvable, not
	// silently searched.
	Gate("search", func(a *searchArgs) string { return a.Path }, safety.SecretPathRule("searches a secret path"))
}

func runSearch(a *searchArgs) (string, string, error) {
	if strings.TrimSpace(a.Pattern) == "" {
		return "", "", fmt.Errorf("empty pattern")
	}
	a.Pattern = vimToPCRE(a.Pattern)
	a.Path = utils.ExpandHome(a.Path)
	args := []string{"--line-number", "--no-heading", "--color", "never"}
	if a.CaseInsensitive {
		args = append(args, "--ignore-case")
	}
	if a.Invert {
		args = append(args, "--invert-match")
	}
	if a.FilesWithMatches {
		args = append(args, "--files-with-matches")
	}
	if a.Context > 0 {
		args = append(args, "--context", fmt.Sprintf("%d", a.Context))
	}
	if a.Count {
		args = append(args, "--count")
	} else {
		// --max-count would cap --count's tally too, so it is only added when
		// listing matches.
		max := a.MaxCount
		if max <= 0 {
			max = searchMaxCount
		}
		args = append(args, "--max-count", fmt.Sprintf("%d", max))
	}
	if a.Glob != "" {
		args = append(args, "--glob", a.Glob)
	}
	args = append(args, "--", a.Pattern)
	if a.Path != "" {
		args = append(args, a.Path)
	}

	// rg exit 2 is an error (bad regex, bad flag, missing file). Surface rg's
	// own message instead of the opaque "exit status 2", with the pattern so
	// a Vim-style regex gets the PCRE hint.
	text, err := runRG(args, rgOpts{
		label:    "rg",
		timeout:  "rg timed out",
		notice:   "\n[truncated: narrow the search or raise max_count]",
		combined: true,
		hint:     fmt.Sprintf("(pattern %q — ripgrep uses PCRE2, not Vim regex)", a.Pattern),
	})
	if err != nil {
		return "", "", err
	}
	return text, "", nil
}

// vimEscapes are the Vim "magic" backslash escapes that have no PCRE meaning.
// They are translated only when at least one is present, so a plain PCRE
// pattern (which would never contain `\(`, `\|`, …) passes through untouched.
var vimEscapes = []struct{ from, to string }{
	{`\%(`, `(?:`},
	{`\(`, `(`},
	{`\)`, `)`},
	{`\|`, `|`},
	{`\{`, `{`},
	{`\}`, `}`},
	{`\<`, `\b`},
	{`\>`, `\b`},
	{`\+`, `+`},
	{`\?`, `?`},
	{`\=`, `?`},
}

// vimToPCRE translates the common Vim magic escapes into PCRE equivalents. It
// only fires when the pattern contains a Vim-specific escape, so it cannot
// mangle a valid PCRE pattern.
func vimToPCRE(p string) string {
	hasVim := false
	for _, e := range vimEscapes {
		if strings.Contains(p, e.from) {
			hasVim = true
			break
		}
	}
	if !hasVim {
		return p
	}
	for _, e := range vimEscapes {
		p = strings.ReplaceAll(p, e.from, e.to)
	}
	return p
}

// truncateHead caps s at read's limits (utils.MaxLines / utils.MaxBytes)
// from the top — grep/file listings are ordered by file, so the head is
// the relevant part. Reports whether anything was cut.
func truncateHead(s string) (string, bool) {
	truncated := false
	lines := strings.Split(s, "\n")
	if len(lines) > utils.MaxLines {
		lines = lines[:utils.MaxLines]
		truncated = true
	}
	s = strings.Join(lines, "\n")
	if len(s) > utils.MaxBytes {
		s = utils.Cap(s, utils.MaxBytes)
		truncated = true
	}
	return s, truncated
}
