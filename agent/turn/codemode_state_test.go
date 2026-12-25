package turn

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"boers.email/yap/agent/internal/testutil"
	"boers.email/yap/agent/wire"
)

func TestCodemodeStateFollowsTranscript(t *testing.T) {
	codes := map[string]string{
		"seed":    `store("cursor", { n: 1, note: "payload-" + "only-in-assets" }); return "seeded";`,
		"advance": `const old = load("cursor"); store("cursor", {n: old.n + 1}); return old.n;`,
		"fail":    `store("cursor", undefined); throw new Error("rollback");`,
		"read":    `return load("cursor")?.n ?? "missing";`,
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Messages []struct{ Role, Content string }
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil || len(req.Messages) == 0 {
			t.Error("bad request", err)
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		for _, msg := range req.Messages {
			if strings.Contains(msg.Content, "codemode_store") || strings.Contains(msg.Content, "payload-only-in-assets") {
				t.Errorf("unexpected state in provider request: %s", msg.Content)
			}
		}
		last := req.Messages[len(req.Messages)-1]
		if last.Role == "tool" {
			testutil.SSE(w, `{"choices":[{"delta":{"content":"done"}}]}`)
			return
		}
		code, ok := codes[last.Content]
		if !ok {
			t.Errorf("unexpected prompt: %q", last.Content)
			http.Error(w, "bad prompt", http.StatusBadRequest)
			return
		}
		args, _ := json.Marshal(map[string]string{"code": code})
		testutil.SSE(w, fmt.Sprintf(`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":%q,"type":"function","function":{"name":"codemode","arguments":%q}}]},"finish_reason":"tool_calls"}]}`, last.Content, args))
	}))
	defer srv.Close()
	testutil.WriteConfigJSON(t, fmt.Sprintf(`{"providers":{"mock":{"base_url":%q}}}`, srv.URL+"/v1"))
	old := wire.SetFrameWriter(io.Discard)
	t.Cleanup(func() { wire.SetFrameWriter(old) })
	turn := func(prefix, action, assets string) (transcript, result string) {
		t.Helper()
		prefix += "\n# @user\n" + action + "\n# @assistant\n"
		allowed := []string{"codemode"}
		req, _ := json.Marshal(Request{Transcript: prefix, AssetsDir: assets, Codemode: true, Tools: &allowed})
		var out bytes.Buffer
		if err := Send("mock", "m1", bytes.NewReader(req), &out); err != nil {
			t.Fatal(err)
		}
		return prefix + out.String(), out.String()
	}
	assets := t.TempDir()
	seed, result := turn("", "seed", assets)
	first := latestCodemodeSnapshot(seed)
	if first == "" || !strings.Contains(result, "\nseeded\n") {
		t.Fatalf("seed did not commit: %s", result)
	}
	// A resumed turn reads the previous asset, even if its result was cleared.
	seed = strings.Replace(seed, "\nseeded\n", "\n[output cleared]\n", 1)
	advanced, result := turn(seed, "advance", assets)
	second := latestCodemodeSnapshot(advanced)
	if !strings.Contains(result, "\n1\n") || second == "" || second == first {
		t.Fatalf("advance did not commit: %s", result)
	}
	failed, result := turn(advanced, "fail", assets)
	if !strings.Contains(result, "rollback") || latestCodemodeSnapshot(failed) != second || strings.Contains(result, "codemode_store") {
		t.Fatalf("failed turn committed state: %s", result)
	}
	_, result = turn(failed, "read", assets)
	if !strings.Contains(result, "\n2\n") || strings.Contains(result, "codemode_store") {
		t.Fatalf("read after failed turn: %s", result)
	}
	// Forks copy session assets, but an older branch can see only its prefix.
	fork := t.TempDir()
	for _, name := range []string{first, second} {
		data, err := os.ReadFile(filepath.Join(assets, name))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(fork, name), data, 0600); err != nil {
			t.Fatal(err)
		}
	}
	_, result = turn(seed, "read", fork)
	if !strings.Contains(result, "\n1\n") {
		t.Fatalf("fork should see only its prefix: %s", result)
	}
	_, result = turn("", "read", fork)
	if !strings.Contains(result, "\nmissing\n") {
		t.Fatalf("assets without transcript reference must be invisible: %s", result)
	}
}
