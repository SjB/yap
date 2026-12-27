package tools

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"
)

func enableCodemode(t *testing.T) {
	t.Helper()
	SetCodemodeEnabled(true)
	t.Cleanup(func() {
		SetCodemodeEnabled(false)
		SetCodemodeBridge(CodemodeBridge{})
		setCodemodeTimeout(30 * time.Second)
	})
}

func TestCodemodeReturnAndThrow(t *testing.T) {
	enableCodemode(t)
	got, _, err := run(t, "codemode", `{"code":"return 1+1"}`)
	if err != nil || got != "2" {
		t.Fatalf("return: %q %v", got, err)
	}
	_, _, err = run(t, "codemode", `{"code":"throw new Error(\"boom\")"}`)
	if err == nil || !strings.Contains(err.Error(), "boom") {
		t.Fatalf("throw: %v", err)
	}
	got, _, err = run(t, "codemode", `{"code":"const s = \"do not use await\"; return s"}`)
	if err != nil || got != "do not use await" {
		t.Fatalf("string: %q %v", got, err)
	}
}

func TestCodemodeParallelAndDependentCalls(t *testing.T) {
	enableCodemode(t)
	setCodemodeTimeout(2 * time.Second)
	started := make(chan struct{}, 2)
	release := make(chan struct{})
	SetCodemodeBridge(CodemodeBridge{
		Tools:    func() []*Tool { return []*Tool{{Name: "read"}, {Name: "next"}} },
		Parallel: func(name string, _ json.RawMessage) bool { return name == "read" },
		Call: func(ctx context.Context, name string, args json.RawMessage) (string, json.RawMessage, error) {
			if name == "read" {
				started <- struct{}{}
				select {
				case <-release:
				case <-ctx.Done():
					return "", nil, ctx.Err()
				}
			}
			return string(args), nil, nil
		},
	})
	go func() {
		for range 2 {
			select {
			case <-started:
			case <-t.Context().Done():
				return
			}
		}
		close(release)
	}()
	got, _, err := run(t, "codemode", `{"code":"const result = await Promise.all([tools.read({n:1}), tools.read({n:2})]); return await tools.next({result: result.map(JSON.parse).map(r => r.n)});"}`)
	if err != nil || got != `{"result":[1,2]}` {
		t.Fatalf("parallel then dependent: %q %v", got, err)
	}
}

func TestCodemodeStopsQueuedCallsOnReturn(t *testing.T) {
	enableCodemode(t)
	SetCodemodeBridge(CodemodeBridge{
		Tools: func() []*Tool { return []*Tool{{Name: "write"}} },
		Call: func(context.Context, string, json.RawMessage) (string, json.RawMessage, error) {
			t.Error("unawaited write ran")
			return "", nil, nil
		},
	})
	got, _, err := run(t, "codemode", `{"code":"tools.write({}); return 'done'"}`)
	if err != nil || got != "done" {
		t.Fatalf("return: %q %v", got, err)
	}
}

func TestCodemodeCancellationStopsPendingWork(t *testing.T) {
	enableCodemode(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	finished := false
	SetCodemodeBridge(CodemodeBridge{
		Tools: func() []*Tool { return []*Tool{{Name: "first"}, {Name: "second"}} },
		Call: func(ctx context.Context, name string, _ json.RawMessage) (string, json.RawMessage, error) {
			if name != "first" {
				t.Errorf("queued call ran after cancellation: %s", name)
			}
			cancel()
			<-ctx.Done()
			finished = true
			return "", nil, ctx.Err()
		},
	})
	_, err := runCodemode(ctx, `await Promise.all([tools.first(), tools.second()])`)
	if !errors.Is(err, context.Canceled) || !finished {
		t.Fatalf("cancelled script did not join its caller: finished=%v, err=%v", finished, err)
	}
}

func TestCodemodeInvalidJSON(t *testing.T) {
	_, _, err := run(t, "codemode", `not json`)
	if err == nil || !strings.Contains(err.Error(), "invalid arguments") {
		t.Fatalf("invalid: %v", err)
	}
}

func TestCodemodeDisabled(t *testing.T) {
	SetCodemodeEnabled(false)
	_, _, err := run(t, "codemode", `{"code":"return 1"}`)
	if err == nil || !strings.Contains(err.Error(), "disabled") {
		t.Fatalf("disabled: %v", err)
	}
}

func TestCodemodeNestedErrorIsCatchable(t *testing.T) {
	enableCodemode(t)
	SetCodemodeBridge(CodemodeBridge{
		Tools: func() []*Tool { return []*Tool{{Name: "read"}} },
		Call: func(_ context.Context, name string, args json.RawMessage) (string, json.RawMessage, error) {
			if name != "read" || !strings.Contains(string(args), "README.md") {
				t.Errorf("call %s %s", name, args)
			}
			return "", nil, errors.New("missing file")
		},
	})
	got, _, err := run(t, "codemode", `{"code":"try { await tools.read({path:\"README.md\"}); return \"no\"; } catch (e) { return e.message; }"}`)
	if err != nil || !strings.Contains(got, "missing file") {
		t.Fatalf("catch: %q %v", got, err)
	}
}

func TestCodemodeDiscoveryAliasCannotShadowRegisteredName(t *testing.T) {
	enableCodemode(t)
	SetCodemodeBridge(CodemodeBridge{
		Tools: func() []*Tool {
			return []*Tool{{Name: "read-file", Description: "Read a document"}, {Name: "read_file", Description: "Read an image"}}
		},
		Call: func(_ context.Context, name string, _ json.RawMessage) (string, json.RawMessage, error) {
			return name, nil, nil
		},
	})
	got, err := runCodemode(t.Context(), `
		const hits = await searchTools("image", {limit: 1});
		return [await tools["read-file"](), await tools.read_file(), hits[0].name];
	`)
	if err != nil || got != `["read-file","read_file","read_file"]` {
		t.Fatalf("alias and ranking: %q %v", got, err)
	}
}

func TestCodemodeDeadline(t *testing.T) {
	enableCodemode(t)
	setCodemodeTimeout(200 * time.Millisecond)
	start := time.Now()
	got, _, err := run(t, "codemode", `{"code":"text('before deadline'); while (true) {}"}`)
	if err == nil || !strings.Contains(err.Error(), "deadline exceeded") || got != "before deadline" {
		t.Fatalf("deadline: output=%q error=%v", got, err)
	}
	if time.Since(start) > 5*time.Second {
		t.Fatalf("deadline took %s", time.Since(start))
	}
}

func TestCodemodeTextOutput(t *testing.T) {
	enableCodemode(t)
	// Pi's durable output oracle orders text items and the return ahead of
	// console output, even if the console calls are interleaved.
	got, err := runCodemode(t.Context(), `text("one"); console.log("log a"); text("two"); console.warn("log b"); return 7`)
	want := "==> text 1/3 <==\none\n==> text 2/3 <==\ntwo\n==> text 3/3 <==\n7\n<console_output>\nlog a\nlog b\n</console_output>"
	if err != nil || got != want {
		t.Fatalf("output = %q, error = %v; want %q", got, err, want)
	}

	got, err = runCodemode(t.Context(), `text({failure: new TypeError("bad input")}); return null`)
	want = "==> text 1/2 <==\n" + `{"failure":{"name":"TypeError","message":"bad input"}}` + "\n==> text 2/2 <==\nnull"
	if err != nil || got != want {
		t.Fatalf("output = %q, error = %v; want %q", got, err, want)
	}
}

func TestCodemodeOutputCap(t *testing.T) {
	enableCodemode(t)
	got, err := runCodemode(t.Context(), `return "x".repeat(60000)`)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(got, "[truncated at 2000 lines / 50KB]") || len(got) > 52*1024 {
		t.Fatalf("output cap: len=%d", len(got))
	}
	got, err = runCodemode(t.Context(), `console.log("🧪".repeat(60000)); return "summary"`)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(got, "summary\n<console_output>\n") || !strings.HasSuffix(got, "[truncated at 2000 lines / 50KB]") || len(got) > 52*1024 {
		t.Fatalf("console cap: len=%d", len(got))
	}
	got, err = runCodemode(t.Context(), `for (let i = 0; i < 3000; i++) text("")`)
	if err != nil || !strings.HasSuffix(got, "[truncated at 2000 lines / 50KB]") || strings.Count(got, "\n") > 2000 {
		t.Fatalf("text item cap: len=%d, error=%v", len(got), err)
	}
}

func TestCodemodeDescriptionStatesAsyncContract(t *testing.T) {
	tool, ok := Get("codemode")
	if !ok {
		t.Fatal("not registered")
	}
	if !strings.Contains(tool.Description, "Promise.allSettled") || !strings.Contains(tool.Description, `{"code":"..."}`) {
		t.Fatalf("description: %s", tool.Description)
	}
}
