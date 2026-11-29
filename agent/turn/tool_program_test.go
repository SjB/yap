package turn

import (
	"reflect"
	"strings"
	"testing"

	"boers.email/yap/agent/document"
)

// TestBashPrograms covers the parsed command trail a bash call's sign-column
// badge reads: wrappers stripped, sudo/doas tracked, names deduplicated.
func TestBashPrograms(t *testing.T) {
	for _, tc := range []struct {
		name, command string
		progs         []string
		priv          bool
	}{
		{"simple", "git status", []string{"git"}, false},
		{"wrapper", "timeout 20 git push", []string{"git"}, false},
		{"sudo", "sudo nixos-rebuild switch", []string{"nixos-rebuild"}, true},
		{"sudo wrapper chain", "env FOO=1 sudo -n make", []string{"make"}, true},
		{"pipeline", "ls | grep foo", []string{"ls", "grep"}, false},
		{"and chain", "cd /tmp && git log", []string{"cd", "git"}, false},
		{"dedup", "git status && git log", []string{"git"}, false},
		{"unparseable", "echo 'unterminated", nil, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			progs, priv := bashPrograms(tc.command)
			if !reflect.DeepEqual(progs, tc.progs) || priv != tc.priv {
				t.Fatalf("bashPrograms(%q) = %v, %v; want %v, %v", tc.command, progs, priv, tc.progs, tc.priv)
			}
		})
	}
}

// TestToolProgramMarker verifies the tool_program event lands inside the tool
// region — after the header, before the closer — so the badge resolves while
// the tool still runs, and that it never leaks into the flattened messages.
func TestToolProgramMarker(t *testing.T) {
	s := runBashSend(t, "printf hi")
	marker := `"type":"tool_program"`
	if strings.Count(s, marker) != 1 {
		t.Fatalf("missing/duplicate tool_program marker:\n%s", s)
	}
	if !strings.Contains(s, `"progs":["printf"]`) || !strings.Contains(s, `"priv":false`) {
		t.Fatalf("tool_program payload wrong:\n%s", s)
	}
	header := strings.Index(s, "<!-- yap:tool ")
	closer := strings.Index(s, "<!-- /yap:tool -->")
	m := strings.Index(s, marker)
	if header < 0 || closer < 0 || m < header || m > closer {
		t.Fatalf("tool_program not inside the tool region:\n%s", s)
	}
	for _, msg := range document.Messages("# @assistant\n" + s) {
		if strings.Contains(msg.Content, "tool_program") {
			t.Fatalf("marker leaked: %+v", msg)
		}
	}
}
