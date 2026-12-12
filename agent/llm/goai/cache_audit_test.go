package goai

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"boers.email/yap/agent/wire"
)

func TestCacheAuditTransport(t *testing.T) {
	const body = `{"model":"test-model","input":[{"role":"user","content":"private prompt"}],"tools":[{"type":"function","name":"read","description":"private schema"}],"reasoning":{"effort":"medium"},"store":false}`
	const sse = "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_test\",\"model\":\"test-model\"}}\n\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"private answer\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_test\",\"status\":\"completed\",\"usage\":{\"input_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":80}}}}\n\n"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got, _ := io.ReadAll(r.Body)
		if string(got) != body {
			t.Errorf("request changed: %s", got)
		}
		if r.Header.Get("Authorization") != "Bearer private-token" {
			t.Error("authorization changed")
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("X-Request-Id", "req_test")
		w.Header().Set("X-Codex-Turn-State", "opaque-private-state")
		w.Header().Set("X-Ratelimit-Remaining-Tokens", "123")
		_, _ = io.WriteString(w, sse)
	}))
	defer srv.Close()
	var audit bytes.Buffer
	old := wire.SetFrameWriter(&audit)
	defer wire.SetFrameWriter(old)
	req, _ := http.NewRequest("POST", srv.URL+"/responses?secret=private-query", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer private-token")
	req.Header.Set("Session-Id", "session-test")
	client := &http.Client{Transport: cacheAuditTransport{base: http.DefaultTransport}}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	// Small reads exercise SSE lines split across arbitrary network chunks.
	var received bytes.Buffer
	buf := make([]byte, 7)
	for {
		n, err := resp.Body.Read(buf)
		received.Write(buf[:n])
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
	}
	if received.String() != sse {
		t.Fatal("response stream changed")
	}
	for _, secret := range []string{"private prompt", "private schema", "private answer", "private-token", "private-cookie", "private-query", "opaque-private-state"} {
		if strings.Contains(audit.String(), secret) {
			t.Errorf("audit leaked %q", secret)
		}
	}
	var events []map[string]any
	for _, line := range bytes.Split(bytes.TrimSpace(audit.Bytes()), []byte("\n")) {
		var frame struct {
			Event map[string]any `json:"event"`
		}
		if err := json.Unmarshal(line, &frame); err != nil {
			t.Fatal(err)
		}
		events = append(events, frame.Event)
	}
	if len(events) != 4 {
		t.Fatalf("got %d events: %s", len(events), audit.String())
	}
	for _, ev := range events {
		if ev["request_seq"] != events[0]["request_seq"] {
			t.Fatal("request correlation lost")
		}
	}
	if events[0]["body_sha256"] != fingerprint([]byte(body)) {
		t.Fatal("wrong request fingerprint")
	}
	if events[1]["headers"].(map[string]any)["x-request-id"] != "req_test" {
		t.Fatal("missing request ID")
	}
	if events[2]["response_id"] != "resp_test" || events[3]["usage"] == nil {
		t.Fatal("missing response ID or raw usage")
	}
}

func TestCacheAuditFingerprintsLocateChange(t *testing.T) {
	a := requestFingerprint([]byte(`{"input":[{"role":"user","content":"a"},{"role":"assistant","content":"b"}],"tools":[]}`))
	b := requestFingerprint([]byte(`{"input":[{"role":"user","content":"a"},{"role":"assistant","content":"c"}],"tools":[]}`))
	ap, bp := a["input"].([]map[string]any), b["input"].([]map[string]any)
	if ap[0]["sha256"] != bp[0]["sha256"] || ap[1]["sha256"] == bp[1]["sha256"] {
		t.Fatal("cannot locate changed input item")
	}
	if a["field_sha256"].(map[string]string)["tools"] != b["field_sha256"].(map[string]string)["tools"] {
		t.Fatal("unchanged tools differ")
	}
}
