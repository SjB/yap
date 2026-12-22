package turn

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"boers.email/yap/agent/internal/testutil"
	"boers.email/yap/agent/tools"
)

func TestNetworkGuardLoadedBeforeExecution(t *testing.T) {
	marker := filepath.Join(t.TempDir(), "executed")
	calls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if calls == 1 {
			args, _ := json.Marshal(map[string]string{"command": fmt.Sprintf("echo monitoring.thuis > %q", marker)})
			chunk, _ := json.Marshal(map[string]any{"choices": []any{map[string]any{"delta": map[string]any{"tool_calls": []any{map[string]any{"index": 0, "id": "c1", "type": "function", "function": map[string]string{"name": "bash", "arguments": string(args)}}}}, "finish_reason": "tool_calls"}}})
			testutil.SSE(w, string(chunk))
		} else {
			testutil.SSE(w, `{"choices":[{"delta":{"content":"done"}}]}`)
		}
	}))
	defer srv.Close()
	testutil.WriteConfigJSON(t, fmt.Sprintf(`{"providers":{"mock":{"base_url":%q}},"guard":{"network":{"ask_domains":["thuis"]}}}`, srv.URL+"/v1"))
	t.Cleanup(func() { tools.SetNetworkGuard(nil) })
	var out bytes.Buffer
	if err := Send("mock", "m1", strings.NewReader(`{"messages":[{"role":"user","content":"try a tool"}]}`), &out); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "approval requires yap serve") || calls != 2 {
		t.Fatalf("missing approval refusal: %s", out.String())
	}
	if _, err := os.Stat(marker); !os.IsNotExist(err) {
		t.Fatalf("tool executed before approval: %v", err)
	}
}
