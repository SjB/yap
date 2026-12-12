package goai

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"time"

	"boers.email/yap/agent/wire"
)

var cacheAuditSeq atomic.Uint64

func cacheAuditClient() *http.Client {
	client := *http.DefaultClient
	transport := client.Transport
	if transport == nil {
		transport = http.DefaultTransport
	}
	client.Transport = cacheAuditTransport{base: transport}
	return &client
}

type cacheAuditTransport struct{ base http.RoundTripper }

func fingerprint(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

// Only allowlisted headers reach the audit; never copy authorization or cookies.
func cacheHeaders(h http.Header) map[string]string {
	out := map[string]string{}
	for k, vs := range h {
		key := strings.ToLower(k)
		switch key {
		case "session-id", "thread-id", "x-client-request-id", "x-request-id", "openai-processing-ms", "openai-version", "cf-ray", "retry-after":
		default:
			if !strings.HasPrefix(key, "x-ratelimit-") && !strings.HasPrefix(key, "x-codex-primary-") && !strings.HasPrefix(key, "x-codex-secondary-") {
				continue
			}
		}
		out[key] = strings.Join(vs, ", ")
	}
	return out
}

func requestFingerprint(body []byte) map[string]any {
	out := map[string]any{"body_sha256": fingerprint(body), "body_bytes": len(body)}
	var fields map[string]json.RawMessage
	if json.Unmarshal(body, &fields) != nil {
		return out
	}
	hashes := map[string]string{}
	for k, v := range fields {
		hashes[k] = fingerprint(v)
	}
	out["field_sha256"] = hashes
	settings := map[string]json.RawMessage{}
	for _, k := range []string{"model", "store", "stream", "prompt_cache_key", "prompt_cache_retention", "reasoning", "service_tier", "temperature", "top_p", "max_output_tokens", "truncation", "parallel_tool_calls"} {
		if v, ok := fields[k]; ok {
			settings[k] = v
		}
	}
	out["settings"] = settings
	for _, k := range []string{"input", "messages", "tools"} {
		var items []json.RawMessage
		if json.Unmarshal(fields[k], &items) != nil {
			continue
		}
		parts := make([]map[string]any, 0, len(items))
		for _, item := range items {
			var value map[string]json.RawMessage
			_ = json.Unmarshal(item, &value)
			part := map[string]any{"sha256": fingerprint(item), "bytes": len(item)}
			for _, key := range []string{"type", "role", "name"} {
				if v, ok := value[key]; ok {
					part[key] = v
				}
			}
			parts = append(parts, part)
		}
		out[k] = parts
	}
	return out
}

func (t cacheAuditTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	// Inspect a copy so instrumentation cannot consume or rewrite the SDK body.
	if req.GetBody == nil {
		return t.base.RoundTrip(req)
	}
	copyBody, err := req.GetBody()
	if err != nil {
		return t.base.RoundTrip(req)
	}
	body, err := io.ReadAll(copyBody)
	_ = copyBody.Close()
	if err != nil {
		return t.base.RoundTrip(req)
	}
	id := cacheAuditSeq.Add(1)
	event := requestFingerprint(body)
	event["type"], event["request_seq"] = "cache_request", id
	event["endpoint"] = req.URL.Scheme + "://" + req.URL.Host + req.URL.Path
	event["headers"] = cacheHeaders(req.Header)
	event["ts"] = time.Now().UTC().Format(time.RFC3339Nano)
	wire.EmitEvent(event)
	start := time.Now()
	resp, err := t.base.RoundTrip(req)
	result := map[string]any{"type": "cache_response", "request_seq": id, "headers_ms": time.Since(start).Milliseconds()}
	if err != nil {
		// Error text can contain URLs or credentials.
		result["transport_error"] = true
	} else {
		result["status"] = resp.StatusCode
		result["headers"] = cacheHeaders(resp.Header)
		if strings.Contains(resp.Header.Get("Content-Type"), "text/event-stream") {
			resp.Body = &cacheAuditBody{ReadCloser: resp.Body, seq: id, start: start}
		}
	}
	wire.EmitEvent(result)
	return resp, err
}

// Observe SSE metadata without retaining output text or changing stream bytes.
type cacheAuditBody struct {
	io.ReadCloser
	seq      uint64
	start    time.Time
	line     []byte
	dropping bool
}

func (b *cacheAuditBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	for _, c := range p[:n] {
		if c == '\n' {
			if !b.dropping {
				b.observe(b.line)
			}
			b.line = b.line[:0]
			b.dropping = false
		} else if !b.dropping {
			if len(b.line) >= 4<<20 {
				b.line = nil
				b.dropping = true
			} else {
				b.line = append(b.line, c)
			}
		}
	}
	return n, err
}

func (b *cacheAuditBody) observe(line []byte) {
	if !bytes.HasPrefix(line, []byte("data:")) {
		return
	}
	var ev struct {
		Type     string `json:"type"`
		Response struct {
			ID          string          `json:"id"`
			Model       string          `json:"model"`
			Status      string          `json:"status"`
			ServiceTier string          `json:"service_tier"`
			Usage       json.RawMessage `json:"usage"`
		} `json:"response"`
	}
	if json.Unmarshal(bytes.TrimSpace(line[5:]), &ev) != nil {
		return
	}
	switch ev.Type {
	case "response.created", "response.completed", "response.failed", "response.incomplete":
		wire.EmitEvent(map[string]any{
			"type": "cache_stream", "request_seq": b.seq, "event": ev.Type,
			"response_id": ev.Response.ID, "model": ev.Response.Model,
			"status": ev.Response.Status, "service_tier": ev.Response.ServiceTier,
			"usage": ev.Response.Usage, "elapsed_ms": time.Since(b.start).Milliseconds(),
		})
	}
}
