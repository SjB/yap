package wire

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"

	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/utils"
)

const (
	// ToolDefaultTimeout is the default execution limit for process-backed tools.
	ToolDefaultTimeout = 120 * time.Second
)

// progressInterval is how often a streamed tool emits a progress frame while
// it runs (a var so tests can shorten it).
var progressInterval = 250 * time.Millisecond

// progressTracker counts the bytes and lines a streamed tool has emitted,
// for the throttled progress frames.
type progressTracker struct {
	bytes atomic.Int64
	lines atomic.Int64
}

func (p *progressTracker) add(b []byte) {
	p.bytes.Add(int64(len(b)))
	p.lines.Add(int64(bytes.Count(b, []byte{'\n'})))
}

func (p *progressTracker) snapshot() (int64, int64) {
	return p.bytes.Load(), p.lines.Load()
}

// ToolOutcome carries metadata alongside a tool's text result. Only the
// completion status is serializable; image data is passed to the model separately.
type ToolOutcome struct {
	Type      string   `json:"type"`
	Outcome   string   `json:"outcome"`
	Code      *int     `json:"code,omitempty"`
	ImageURLs []string `json:"-"`
}

func AbnormalOutcome(outcome string) *ToolOutcome {
	return &ToolOutcome{Type: "tool_outcome", Outcome: outcome}
}

// RunStreamed runs a tool process with stdout and stderr merged into a temp
// log that the Lua side follows live (tool_start/tool_end announce the log path).
// stdin is /dev/null. On timeout the whole process group is SIGKILLed. cmd
// must already have SysProcAttr.Setpgid set and its Dir validated.
func RunStreamed(name, command string, cmd *exec.Cmd, timeout time.Duration) (text string, exitCode int, err error) {
	return RunStreamedOutcome(name, command, cmd, timeout, nil)
}

// RunStreamedOutcome also reports typed execution status without inspecting output.
func RunStreamedOutcome(name, command string, cmd *exec.Cmd, timeout time.Duration, outcome **ToolOutcome) (text string, exitCode int, err error) {
	return RunStreamedResult(TurnContext(), name, command, cmd, timeout, outcome, nil)
}

// StreamResult is the command output window used by Code Mode. It excludes
// the human-readable decorations applied to the direct tool result.
type StreamResult struct {
	Output          string  `json:"output"`
	Truncated       bool    `json:"truncated"`
	FullOutputPath  string  `json:"full_output_path,omitempty"`
	FullOutputError string  `json:"full_output_error,omitempty"`
	ExitCode        int     `json:"exit_code"`
	WallTimeSeconds float64 `json:"wall_time_seconds"`
}

const maxStreamResultOutput = 1 << 20

// RunStreamedResult optionally captures structured output from the same process log.
func RunStreamedResult(ctx context.Context, name, command string, cmd *exec.Cmd, timeout time.Duration, outcome **ToolOutcome, result *StreamResult) (text string, exitCode int, err error) {
	if err := ctx.Err(); err != nil {
		return "", -1, err
	}
	if result != nil {
		*result = StreamResult{}
	}
	if outcome != nil {
		*outcome = nil
		defer func() {
			if err != nil {
				*outcome = AbnormalOutcome("error")
			}
		}()
	}
	out, err := os.CreateTemp(utils.ScratchBase(), "yap-"+name+"-*.log")
	if err != nil {
		return "", -1, err
	}
	outPath := out.Name()
	EmitEvent(map[string]string{"type": "tool_start", "name": name, "log": outPath, "command": safety.Scrub(command)})
	var tracker progressTracker
	cmd.Stdin = nil // /dev/null
	// The merged output is normalized before writing to the temp log and
	// framing for the live tail.
	writer := &plainOutputWriter{out: out, log: outPath, tracker: &tracker}
	// Route the child's stdout/stderr through an explicit pipe into writer,
	// rather than assigning writer directly. exec.Cmd spawns a copying
	// goroutine (which Wait blocks on until EOF) only when the writer is not
	// an *os.File; a background daemon that inherits stdout (wl-copy, `… &`,
	// nohup) keeps that pipe open and would make Wait sit until the timeout.
	// With an *os.File on the child side, Wait returns as soon as the direct
	// child exits, and we drain the pipe ourselves without waiting for a
	// grandchild to close its copy.
	pr, pw, err := os.Pipe()
	if err != nil {
		_ = out.Close()
		_ = os.Remove(outPath)
		return "", -1, err
	}
	cmd.Stdout = pw
	cmd.Stderr = pw

	if err := cmd.Start(); err != nil {
		_ = pr.Close()
		_ = pw.Close()
		_ = out.Close()
		_ = os.Remove(outPath)
		return "", -1, err
	}
	// Close our write end so EOF arrives when the child closes its copies.
	_ = pw.Close()
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		// The error is an artificial read deadline or a closed pipe — either
		// way it means "stop reading", and the bytes already drained stay in
		// the temp log.
		_, _ = io.Copy(writer, pr)
		_ = pr.Close()
	}()
	// Emit a throttled progress frame while the tool runs, so the closed tool
	// fold shows real output throughput instead of only wall-clock time. A timer
	// drives it (not the output) so a quiet command still reports elapsed time.
	start := time.Now()
	stop := make(chan struct{})
	progressDone := make(chan struct{})
	go func() {
		defer close(progressDone)
		t := time.NewTicker(progressInterval)
		defer t.Stop()
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				b, l := tracker.snapshot()
				EmitProgress(outPath, name, b, l, time.Since(start).Milliseconds())
			}
		}
	}()
	// out must stay open until the reader goroutine above has finished writing
	// to it through writer.
	defer func() { _ = out.Close() }()
	pgid := cmd.Process.Pid // Setpgid: child is the group leader
	Track(pgid)
	defer Untrack(pgid)

	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()

	timedOut := false
	cancelled := false
	select {
	case err = <-done:
	case <-ctx.Done():
		cancelled = true
		_ = syscall.Kill(-pgid, syscall.SIGKILL) // the whole tree
		err = <-done
	case <-time.After(timeout):
		timedOut = true
		_ = syscall.Kill(-pgid, syscall.SIGKILL) // the whole tree
		err = <-done
	}
	// Let the reader drain buffered bytes even if it has not reached its next
	// Read yet. Bound the wait if a descendant is still holding the pipe open.
	_ = pr.SetReadDeadline(time.Now().Add(100 * time.Millisecond))
	<-readDone
	writer.flush()
	close(stop)
	<-progressDone // no progress frames after tool_end
	// Let the Lua side drain the final bytes before an untruncated log is
	// removed; deleting it here raced the drain.
	var size int64
	if st, statErr := os.Stat(outPath); statErr == nil {
		size = st.Size()
	}
	text, truncated := readToolTail(outPath, size)
	if result != nil && !cancelled {
		result.WallTimeSeconds = math.Round(time.Since(start).Seconds()*10) / 10
		result.capture(out, size)
	}
	EmitEvent(map[string]any{"type": "tool_end", "name": name, "log": outPath, "truncated": truncated || result != nil && result.FullOutputPath != ""})

	if cancelled {
		// The turn was cancelled: the tail gets its final bytes and the log
		// is cleaned up, but the result is moot (the model will not see it).
		return "", -1, ctx.Err()
	}

	exit := 0
	if ee, ok := err.(*exec.ExitError); ok {
		exit = ee.ExitCode() // -1 when killed by signal
	} else if err != nil {
		_ = os.Remove(outPath)
		return "", -1, fmt.Errorf("run: %w", err)
	}

	if result != nil {
		result.ExitCode = exit
	}
	if truncated {
		text = fmt.Sprintf("[truncated: showing tail; full output (%d bytes) at %s]\n%s", size, outPath, text)
	}
	if strings.TrimSpace(text) == "" {
		text = "(no output)"
	}
	if timedOut {
		text += fmt.Sprintf("\n[timed out after %s; process group killed]", timeout)
	}
	if exit != 0 {
		text += fmt.Sprintf("\n[exit code %d]", exit)
	}
	if outcome != nil {
		if timedOut {
			*outcome = AbnormalOutcome("timeout")
		} else if exit != 0 {
			*outcome = AbnormalOutcome("exit")
			(*outcome).Code = &exit
		}
	}
	return text, exit, nil
}

// Capture before tool_end: the frontend can remove unreferenced logs then.
func (r *StreamResult) capture(file *os.File, size int64) {
	r.Truncated = size > maxStreamResultOutput
	if !r.Truncated {
		p := make([]byte, int(size))
		n, err := file.ReadAt(p, 0)
		r.Output = string(p[:n])
		if err != nil {
			r.FullOutputError = err.Error()
		}
		return
	}
	half := maxStreamResultOutput / 2
	head, tail := make([]byte, half), make([]byte, half)
	n, headErr := file.ReadAt(head, 0)
	m, tailErr := file.ReadAt(tail, size-int64(half))
	// Exclude code points split by the two cuts.
	if n > 0 {
		last := n - 1
		for last > 0 && !utf8.RuneStart(head[last]) {
			last--
		}
		if !utf8.FullRune(head[last:n]) {
			n = last
		}
	}
	first := 0
	for first < m && !utf8.RuneStart(tail[first]) {
		first++
	}
	r.Output = fmt.Sprintf("%s\n\n[... %d bytes omitted ...]\n\n%s", head[:n], size-int64(n+m-first), tail[first:m])
	r.FullOutputPath = file.Name()
	if headErr != nil || tailErr != nil {
		r.FullOutputError = fmt.Sprintf("could not capture output window: %v, %v", headErr, tailErr)
	}
}

// plainOutputWriter removes terminal styling and keeps only the final version
// of a carriage-return-overwritten line (e.g. a test runner's progress bar).
// Escape sequences may span writes, so parsing happens before framing or
// saving output. Newlines and the final unterminated line are emitted in order.
type plainOutputWriter struct {
	out     io.Writer
	log     string
	tracker *progressTracker
	line    []byte
	escape  int // 0: text, 1: ESC, 2: CSI, 3: OSC, 4: OSC ESC
}

func (w *plainOutputWriter) emit(p []byte) {
	_, _ = w.out.Write(p)
	EmitToolOutput(w.log, string(p))
	w.tracker.add(p)
}

func (w *plainOutputWriter) Write(p []byte) (int, error) {
	var completed []byte
	for _, b := range p {
		switch w.escape {
		case 1:
			switch b {
			case '[':
				w.escape = 2
			case ']':
				w.escape = 3
			default:
				w.escape = 0
			}
			continue
		case 2: // CSI ends with a byte in 0x40..0x7e
			if b >= 0x40 && b <= 0x7e {
				w.escape = 0
			}
			continue
		case 3:
			switch b {
			case '\a':
				w.escape = 0
			case 0x1b:
				w.escape = 4
			}
			continue
		case 4:
			if b == '\\' {
				w.escape = 0
			} else {
				w.escape = 3
			}
			continue
		}
		switch b {
		case 0x1b:
			w.escape = 1
		case '\r':
			w.line = w.line[:0]
		case '\n':
			completed = append(completed, w.line...)
			completed = append(completed, '\n')
			w.line = w.line[:0]
		default:
			w.line = append(w.line, b)
		}
	}
	if len(completed) > 0 {
		w.emit(completed)
	}
	return len(p), nil
}

func (w *plainOutputWriter) flush() {
	if len(w.line) > 0 {
		w.emit(w.line)
		w.line = nil
	}
}

// readToolTail keeps the last lines/bytes of command output (the shared
// utils.MaxLines / utils.MaxBytes caps, applied from the tail rather than the
// head).
func readToolTail(path string, size int64) (string, bool) {
	f, err := os.Open(path)
	if err != nil {
		return "", false
	}
	defer f.Close() //nolint:errcheck // read-only: close on return
	truncated := false
	if size > utils.MaxBytes {
		if _, err := f.Seek(size-utils.MaxBytes, io.SeekStart); err == nil {
			truncated = true
		}
	}
	data, _ := io.ReadAll(f)
	s := string(data)
	if truncated {
		if i := strings.IndexByte(s, '\n'); i >= 0 {
			s = s[i+1:] // drop the partial first line
		}
	}
	if lines := strings.Split(s, "\n"); len(lines) > utils.MaxLines {
		s = strings.Join(lines[len(lines)-utils.MaxLines:], "\n")
		truncated = true
	}
	return s, truncated
}
