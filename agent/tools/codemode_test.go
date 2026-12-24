package tools

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func enableCodemode(t *testing.T) {
	t.Helper()
	SetCodemodeEnabled(true)
	t.Cleanup(func() {
		SetCodemodeEnabled(false)
		SetNestedCaller(nil)
		setCodemodeTimeout(30 * time.Second)
	})
}

func TestCodemodeReturnAndThrow(t *testing.T) {
	enableCodemode(t)
	got, _, err := run(t, "codemode", `{"source":"return 1+1"}`)
	if err != nil || got != "2" {
		t.Fatalf("return: %q %v", got, err)
	}
	_, _, err = run(t, "codemode", `{"source":"throw new Error(\"boom\")"}`)
	if err == nil || !strings.Contains(err.Error(), "boom") {
		t.Fatalf("throw: %v", err)
	}
	got, _, err = run(t, "codemode", `{"source":"const s = \"do not use await\"; return s"}`)
	if err != nil || got != "do not use await" {
		t.Fatalf("string: %q %v", got, err)
	}
}

func TestCodemodeRejectsAsyncBeforeRunning(t *testing.T) {
	enableCodemode(t)
	called := false
	SetNestedCaller(func(string, json.RawMessage) (string, error) {
		called = true
		return "ran", nil
	})
	for _, src := range []string{
		`await tools.read({path:"README.md"})`,
		`async function f(){ return 1 } return f()`,
		`return Promise.resolve(1)`,
		"return `x ${await tools.read({path:\"a\"})}`",
	} {
		called = false
		raw, err := json.Marshal(map[string]string{"source": src})
		if err != nil {
			t.Fatal(err)
		}
		_, _, err = run(t, "codemode", string(raw))
		if err == nil || !strings.Contains(err.Error(), "does not accept await") {
			t.Fatalf("%s: %v", src, err)
		}
		if called {
			t.Fatalf("%s ran a tool", src)
		}
	}
	got, _, err := run(t, "codemode", `{"source":"return `+"`do not use await`"+`"}`)
	if err != nil || got != "do not use await" {
		t.Fatalf("template text: %q %v", got, err)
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
	_, _, err := run(t, "codemode", `{"source":"return 1"}`)
	if err == nil || !strings.Contains(err.Error(), "disabled") {
		t.Fatalf("disabled: %v", err)
	}
}

func TestCodemodeNestedErrorIsCatchable(t *testing.T) {
	enableCodemode(t)
	SetNestedCaller(func(name string, args json.RawMessage) (string, error) {
		if name != "read" || !strings.Contains(string(args), "README.md") {
			t.Fatalf("call %s %s", name, args)
		}
		return "", errString("missing file")
	})
	got, _, err := run(t, "codemode", `{"source":"try { tools.read({path:\"README.md\"}); return \"no\"; } catch (e) { return e.message; }"}`)
	if err != nil || !strings.Contains(got, "missing file") {
		t.Fatalf("catch: %q %v", got, err)
	}
}

type errString string

func (e errString) Error() string { return string(e) }

func TestCodemodeDeadline(t *testing.T) {
	enableCodemode(t)
	setCodemodeTimeout(200 * time.Millisecond)
	start := time.Now()
	_, _, err := run(t, "codemode", `{"source":"while (true) {}"}`)
	if err == nil || !strings.Contains(err.Error(), "deadline exceeded") {
		t.Fatalf("deadline: %v", err)
	}
	if time.Since(start) > 5*time.Second {
		t.Fatalf("deadline took %s", time.Since(start))
	}
}

func TestCodemodeOutputCap(t *testing.T) {
	enableCodemode(t)
	_, _, err := run(t, "codemode", `{"source":"var s = \"\"; for (var i = 0; i < 600; i++) s += \"`+strings.Repeat("x", 100)+`\"; return s;"}`)
	if err != nil {
		t.Fatal(err)
	}
	got, _, err := run(t, "codemode", `{"source":"var s = \"\"; for (var i = 0; i < 600; i++) s += \"`+strings.Repeat("x", 100)+`\"; return s;"}`)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(got, "[truncated at 2000 lines / 50KB]") || len(got) > 60*1024 {
		t.Fatalf("cap len=%d tail=%q", len(got), got[len(got)-80:])
	}
}

func TestCodemodeDescriptionStatesSyncContract(t *testing.T) {
	tool, ok := Get("codemode")
	if !ok {
		t.Fatal("not registered")
	}
	if !strings.Contains(tool.Description, "Do not write await") || !strings.Contains(tool.Description, `{"source":"..."}`) {
		t.Fatalf("description: %s", tool.Description)
	}
}
