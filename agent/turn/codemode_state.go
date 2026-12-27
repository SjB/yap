package turn

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"boers.email/yap/agent/document"
)

const maxCodemodeSnapshot = 16 << 20 // Includes JSON escaping and entry delimiters.

var codemodeSnapshotName = regexp.MustCompile(`^codemode-state-[0-9]+\.json$`)

type codemodeTurnState struct {
	assets, transcript string
	loaded             bool
	snapshot, pending  string
	err                error
}

func (s *codemodeTurnState) load() (string, error) {
	if !s.loaded {
		s.loaded = true
		if s.assets != "" {
			if name := latestCodemodeSnapshot(s.transcript); name != "" {
				s.snapshot, s.err = readCodemodeSnapshot(filepath.Join(s.assets, name))
				if s.err != nil {
					s.err = fmt.Errorf("read Code Mode state: %w", s.err)
				}
			}
		}
	}
	return s.snapshot, s.err
}

func readCodemodeSnapshot(path string) (string, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() || info.Size() > maxCodemodeSnapshot || info.Size() == 0 {
		return "", fmt.Errorf("invalid Code Mode state file")
	}
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxCodemodeSnapshot+1))
	if err != nil {
		return "", err
	}
	if len(data) > maxCodemodeSnapshot || len(data) == 0 || data[0] != '[' {
		return "", fmt.Errorf("invalid Code Mode state snapshot")
	}
	return string(data), nil
}

func (s *codemodeTurnState) save(ctx context.Context, snapshot string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if len(snapshot) > maxCodemodeSnapshot {
		return fmt.Errorf("Code Mode state snapshot is too large")
	}
	if s.assets != "" {
		if err := os.MkdirAll(s.assets, 0700); err != nil {
			return fmt.Errorf("create Code Mode state directory: %w", err)
		}
		f, err := os.CreateTemp(s.assets, "codemode-state-*.json")
		if err != nil {
			return fmt.Errorf("create Code Mode state file: %w", err)
		}
		_, writeErr := f.WriteString(snapshot)
		closeErr := f.Close()
		for _, err := range []error{writeErr, closeErr, ctx.Err()} {
			if err != nil {
				_ = os.Remove(f.Name())
				return fmt.Errorf("save Code Mode state: %w", err)
			}
		}
		// Publish only after the file is complete. The immutable snapshot is
		// copied by Yap's existing fork asset handling; only transcript refs
		// determine which snapshot is live.
		s.pending = filepath.Base(f.Name())
	}
	s.snapshot = snapshot
	return nil
}

func (s *codemodeTurnState) takeEvent() any {
	if s.pending == "" {
		return nil
	}
	event := map[string]string{"type": "codemode_store", "snapshot": s.pending}
	s.pending = ""
	return event
}

func latestCodemodeSnapshot(transcript string) string {
	doc := document.Parse(transcript)
	heading := len(doc.Headings) - 1
	const open, close = "<!-- yap:event ", " -->"
	for i := len(doc.Regions) - 1; i >= 0; i-- {
		r := doc.Regions[i]
		if r.Kind != "tool" || r.Unclosed || r.MetadataStart == 0 || r.Finish <= r.MetadataStart {
			continue
		}
		for heading >= 0 && doc.Headings[heading].Line >= r.Start {
			heading--
		}
		if heading < 0 || doc.Headings[heading].Role != "assistant" {
			continue
		}
		h := document.DecodeToolHeader(doc.Lines, r)
		if h == nil || h.Name != "codemode" {
			continue
		}
		// The store event is emitted on the last line before the tool closer.
		line := strings.TrimRight(doc.Lines[r.Finish-2], " \t\r")
		if !strings.HasPrefix(line, open) || !strings.HasSuffix(line, close) {
			continue
		}
		var ev struct{ Type, Snapshot string }
		if json.Unmarshal([]byte(line[len(open):len(line)-len(close)]), &ev) == nil &&
			ev.Type == "codemode_store" && codemodeSnapshotName.MatchString(ev.Snapshot) {
			return ev.Snapshot
		}
	}
	return ""
}
