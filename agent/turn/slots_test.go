package turn

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"boers.email/yap/agent/document"
	"boers.email/yap/agent/internal/testutil"
	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/render"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/wire"
)

type slotFrame struct {
	Type  string                    `json:"type"`
	Slot  string                    `json:"slot"`
	State string                    `json:"state"`
	Text  string                    `json:"text"`
	Event struct{ Type, ID string } `json:"event"`
}
type slotFrameSink chan slotFrame

func (s slotFrameSink) Write(p []byte) (int, error) {
	var f slotFrame
	if err := json.Unmarshal(p, &f); err != nil {
		return 0, err
	}
	s <- f
	return len(p), nil
}

func TestParallelSlotsLiveAndCanonical(t *testing.T) {
	const name = "slot_test_tool"
	release := make([]chan struct{}, 6)
	for i := range release {
		release[i] = make(chan struct{})
	}
	defer func() {
		for _, ch := range release {
			select {
			case <-ch:
			default:
				close(ch)
			}
		}
	}()
	err := tools.RegisterRaw(name, "blocked test tool", json.RawMessage(`{"type":"object"}`), func(raw json.RawMessage) (string, string, error) {
		var a struct {
			Index int `json:"index"`
		}
		json.Unmarshal(raw, &a)
		<-release[a.Index]
		if a.Index == 1 {
			return "", "", fmt.Errorf("second failed")
		}
		return fmt.Sprintf("result-%d", a.Index), "", nil
	})
	if err != nil {
		t.Fatal(err)
	}
	defer tools.UnregisterPrefix(name)
	parallelTools[name] = true
	defer delete(parallelTools, name)
	var requests int
	chat := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requests++
		if requests == 1 {
			testutil.ToolRound(w,
				testutil.TaskCall("same", name, map[string]any{"index": 0}),
				testutil.TaskCall("c1", name, map[string]any{"index": 1}),
				testutil.TaskCall("c2", name, map[string]any{"index": 2}),
				testutil.TaskCall("c3", name, map[string]any{"index": 3}),
				testutil.TaskCall("c4", name, map[string]any{"index": 4}),
				testutil.TaskCall("c5", name, map[string]any{"index": 5}))
		} else if requests == 2 {
			testutil.ToolRound(w, testutil.TaskCall("same", name, map[string]any{"index": 0}), testutil.TaskCall("c1", name, map[string]any{"index": 1}))
		} else {
			testutil.SSE(w, `{"choices":[{"delta":{"content":"finished"}}]}`)
		}
	}))
	defer chat.Close()
	testutil.WriteConfig(t, `"mock":{"base_url":"`+chat.URL+`/v1","api_key_env":"YAP_TEST_KEY"}`)
	t.Setenv("YAP_TEST_KEY", "k")
	frames := make(slotFrameSink, 256)
	old := wire.SetFrameWriter(frames)
	defer wire.SetFrameWriter(old)
	var hist NativeHistory
	done := make(chan error, 1)
	go func() {
		done <- RunCached(context.Background(), "mock", "m1", Request{Messages: []Message{{Role: "user", Content: "run"}}}, wire.TextWriter(), func() Boundary { return Boundary{} }, nil, &hist)
	}()
	next := func() slotFrame {
		t.Helper()
		select {
		case f := <-frames:
			return f
		case <-time.After(5 * time.Second):
			t.Fatal("timed out waiting for frame")
			return slotFrame{}
		}
	}
	slots := map[string]string{}
	calls := 0
	running := 0
	for running < maxConcurrentTasks {
		f := next()
		switch f.Type {
		case "tool_slot":
			if !strings.Contains(f.Text, "<!-- yap:tool") || !strings.HasSuffix(f.Text, "<!-- /yap:tool -->\n\n") {
				t.Fatalf("incomplete slot: %+v", f)
			}
			slots[f.Slot] = f.Text
		case "event":
			if f.Event.Type == "tool_call" {
				calls++
			}
		case "tool_slot_state":
			if len(slots) != 6 || calls != 6 || f.State != "running" {
				t.Fatalf("dispatch before all headers/audits: %d slots, %d calls, %+v", len(slots), calls, f)
			}
			running++
		case "tool_slot_result":
			t.Fatal("blocked tool finished")
		}
	}
	close(release[1])
	for {
		f := next()
		if f.Type == "tool_slot_result" {
			if f.Slot != "0:1" || !strings.Contains(f.Text, "second failed") || !strings.Contains(f.Text, `"type":"tool_outcome"`) || strings.Contains(f.Text, "<!-- /yap:tool") {
				t.Fatalf("bad first completion: %+v", f)
			}
			break
		}
	}
	for i, ch := range release {
		if i != 1 {
			close(ch)
		}
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("turn stuck")
	}
	close(frames)
	for f := range frames {
		if f.Type == "text" && (strings.Contains(f.Text, "yap:tool") || strings.Contains(f.Text, "result-")) {
			t.Fatalf("duplicate canonical text: %+v", f)
		}
		if f.Type == "tool_slot" {
			if _, exists := slots[f.Slot]; exists {
				t.Fatalf("slot reused across rounds: %s", f.Slot)
			}
			slots[f.Slot] = f.Text
		}
	}
	if len(slots) != 8 {
		t.Fatalf("got %d slots", len(slots))
	}
	var outputs []string
	for _, m := range hist.native {
		for _, p := range m.Content {
			if p.Type == llm.PartToolResult {
				outputs = append(outputs, p.ToolOutput)
			}
		}
	}
	want := []string{"result-0", "error: second failed", "result-2", "result-3", "result-4", "result-5", "result-0", "error: second failed"}
	if fmt.Sprint(outputs) != fmt.Sprint(want) {
		t.Fatalf("native results out of order: %q", outputs)
	}
	canonical := strings.Join(hist.full, "\n")
	if strings.Count(canonical, "<!-- /yap:tool -->") != 8 {
		t.Fatalf("cache missing regions: %s", canonical)
	}
	if strings.Index(canonical, "result-0") > strings.Index(canonical, "second failed") {
		t.Fatal("cache regions out of order")
	}
	if len(hist.expect) == 0 || len(document.VisibleLines(canonical)) == 0 {
		t.Fatal("missing canonical cache")
	}
}

// Plain Send keeps canonical text and does not send replacement frames to its
// separate audit channel. Rendering must match the framed cache byte-for-byte.
func TestParallelPlainCanonical(t *testing.T) {
	calls := []llm.ToolCall{
		{ID: "a", Name: "read", Input: json.RawMessage(`{"file_path":"/nonexistent/yap-slot-test-a"}`)},
		{ID: "b", Name: "read", Input: json.RawMessage(`{"file_path":"/nonexistent/yap-slot-test-b"}`)},
	}
	var frames, plain, expected bytes.Buffer
	old := wire.SetFrameWriter(&frames)
	defer wire.SetFrameWriter(old)
	results := runParallelRound(calls, 2, false, &plain)
	out := bufio.NewWriter(&expected)
	for i, call := range calls {
		render.EmitToolHeader(out, call)
		render.EmitToolResult(out, results[i].result, results[i].ui)
		if results[i].outcome != nil {
			fmt.Fprintf(out, "<!-- yap:event %s -->\n", render.MarshalCommentJSON(results[i].outcome, ""))
		}
		render.EmitToolCloser(out)
	}
	if plain.String() != expected.String() {
		t.Fatalf("changed canonical output:\n%s", plain.String())
	}
	if strings.Contains(frames.String(), `"type":"tool_slot`) {
		t.Fatalf("plain writer received slots: %s", frames.String())
	}
	if strings.Count(frames.String(), `"type":"tool_call"`) != 2 || strings.Count(frames.String(), `"type":"tool_result"`) != 2 {
		t.Fatalf("missing audits: %s", frames.String())
	}
	var cached bytes.Buffer
	runParallelRound(calls, 2, true, &cached)
	if cached.String() != plain.String() {
		t.Fatalf("framed canonical differs:\n%s", cached.String())
	}
}
