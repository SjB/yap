package utils

import (
	"strings"
	"testing"
	"unicode/utf8"
)

// The byte cap must not split a multi-byte character and must leave short
// input alone: half a rune in a tool result makes Neovim read the transcript
// back as latin1 and re-encode it.
func TestCapKeepsRuneBoundary(t *testing.T) {
	s := strings.Repeat("日", 10) // 30 bytes, 3 bytes per rune
	got := Cap(s, 5)
	if len(got) > 5 {
		t.Fatalf("Cap returned %d bytes, want <= 5", len(got))
	}
	if !utf8.ValidString(got) || got != "日" {
		t.Fatalf("Cap split a rune: %q", got)
	}
	if Cap("abc", 5) != "abc" {
		t.Fatalf("Cap(%q, 5) = %q, want it passed through", "abc", Cap("abc", 5))
	}
	if Cap("abc", 3) != "abc" {
		t.Fatalf("Cap cut an exact fit: %q", Cap("abc", 3))
	}
	if got := Cap("日abc", 1); got != "" || !utf8.ValidString(got) {
		t.Fatalf("Cap(%q, 1) = %q, want an empty, valid string", "日abc", got)
	}
}

// CapNotice appends the tool-specific notice only when it actually cut, and
// never counts the notice against the cap.
func TestCapNotice(t *testing.T) {
	if got := CapNotice("日abc", 2, "\n[cut]"); got != "\n[cut]" || !utf8.ValidString(got) {
		t.Fatalf("truncation split a rune: %q", got)
	}
	if got := CapNotice("日abc", 6, "\n[cut]"); got != "日abc" {
		t.Fatalf("short input changed: %q", got)
	}
	if got := CapNotice(strings.Repeat("x", 100), 10, "\n[truncated at 50KB]"); got != strings.Repeat("x", 10)+"\n[truncated at 50KB]" {
		t.Fatalf("notice not appended: %q", got)
	}
}

// CapRunes caps on runes, not bytes, so CJK text keeps the same number of
// visible characters as Latin text.
func TestCapRunes(t *testing.T) {
	got := CapRunes("éééééééééé", 4, "…")
	if !utf8.ValidString(got) || utf8.RuneCountInString(got) != 5 { // 4 runes + ellipsis
		t.Fatalf("CapRunes = %q, want 4 runes plus an ellipsis", got)
	}
	if got := CapRunes("abc", 4, "…"); got != "abc" {
		t.Fatalf("short input changed: %q", got)
	}
}
