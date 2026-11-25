package utils

import "unicode/utf8"

// MaxLines and MaxBytes bound the text a content-bearing tool result may carry
// into context. Every such tool (read, bash, fetch, search, glob, mcp) uses
// the same limits, so the caps live here instead of one constant per package.
// Same limits as pi's read tool (doc: R-tool-region result policy).
const (
	MaxLines = 2000
	MaxBytes = 50 * 1024
)

// Cap cuts s to at most n bytes, backing off to the last rune boundary so a
// multi-byte character is never split. The result is always valid UTF-8: a
// tool result with half a rune in it makes Neovim read the transcript back as
// latin1 ('fileencodings' falls back there) and re-encode it on :write.
func Cap(s string, n int) string {
	if len(s) <= n {
		return s
	}
	s = s[:n]
	// DecodeLastRuneInString reports (RuneError, 1) for a truncated trailing
	// sequence; drop those bytes until the tail is a whole rune.
	for len(s) > 0 {
		if r, size := utf8.DecodeLastRuneInString(s); r == utf8.RuneError && size <= 1 {
			s = s[:len(s)-1]
			continue
		}
		break
	}
	return s
}

// CapNotice caps a text result (see Cap) and appends its tool-specific notice
// only when content was cut. The cap is on content, not on the notice: a
// caller passes the notice ("\n[truncated at 50KB]", "\n[truncated]", …) that
// tells the model what to do about it.
func CapNotice(s string, n int, notice string) string {
	if len(s) <= n {
		return s
	}
	return Cap(s, n) + notice
}

// CapRunes caps s at n runes and appends suffix when it had to cut. Rune
// counting is the right unit for display strings (a tool description, a task
// preview): the cap is "how much the reader sees", and a byte cap there would
// cut CJK text far shorter than its Latin equivalent. Runes are never split,
// which also keeps a provider from rejecting the request over half a
// character and Neovim from reading the transcript back as latin1.
func CapRunes(s string, n int, suffix string) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n]) + suffix
}
