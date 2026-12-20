package mcp

import (
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
)

func TestHeaderClientCrossOriginRedirect(t *testing.T) {
	for _, change := range []string{"host", "port", "scheme", "scheme-downgrade"} {
		for _, header := range []string{"X-MCP-Key", "Authorization", ""} {
			t.Run(change+"/"+header, func(t *testing.T) {
				var targetHits atomic.Int32
				target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					targetHits.Add(1)
				}))
				defer target.Close()
				var destination string
				var sourceHits atomic.Int32
				handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					sourceHits.Add(1)
					if header != "" && r.Header.Get(header) != "dummy-credential" {
						t.Error("initial request missing configured header")
					}
					http.Redirect(w, r, destination, http.StatusTemporaryRedirect)
				})
				var source *httptest.Server
				if change == "scheme-downgrade" {
					source = httptest.NewTLSServer(handler)
				} else {
					source = httptest.NewServer(handler)
				}
				defer source.Close()
				u, err := url.Parse(source.URL)
				if err != nil {
					t.Fatal(err)
				}
				switch change {
				case "host":
					u.Host = "localhost:" + u.Port()
				case "port":
					u, err = url.Parse(target.URL)
					if err != nil {
						t.Fatal(err)
					}
				case "scheme":
					u.Scheme = "https"
				case "scheme-downgrade":
					u.Scheme = "http"
				}
				destination = u.String()
				headers := map[string]string{}
				if header != "" {
					headers[header] = "dummy-credential"
				}
				cl, err := headerClient(source.URL, headers)
				if err != nil {
					t.Fatal(err)
				}
				rt := cl.Transport.(headerRoundTripper)
				rt.base = source.Client().Transport
				cl.Transport = rt
				resp, err := cl.Get(source.URL)
				if resp != nil {
					resp.Body.Close()
				}
				if err == nil || !strings.Contains(err.Error(), "MCP cross-origin redirect rejected") {
					t.Fatalf("redirect error = %v", err)
				}
				if sourceHits.Load() != 1 || targetHits.Load() != 0 {
					t.Fatalf("source hits = %d, target hits = %d", sourceHits.Load(), targetHits.Load())
				}
			})
		}
	}
}

func TestHeaderClientSameOriginRedirect(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if r.Header.Get("X-MCP-Key") != "dummy-custom" || r.Header.Get("Authorization") != "Bearer dummy-auth" {
			t.Error("request missing configured headers")
		}
		switch r.URL.Path {
		case "/start":
			http.Redirect(w, r, "/finish", http.StatusTemporaryRedirect)
		case "/loop":
			http.Redirect(w, r, "/loop", http.StatusTemporaryRedirect)
		default:
			if r.Method != http.MethodPost {
				t.Errorf("method = %s", r.Method)
			}
			body, _ := io.ReadAll(r.Body)
			if string(body) != "dummy-body" {
				t.Errorf("body = %q", body)
			}
		}
	}))
	defer srv.Close()
	cl, err := headerClient(srv.URL, map[string]string{
		"X-MCP-Key": "dummy-custom", "Authorization": "Bearer dummy-auth",
	})
	if err != nil {
		t.Fatal(err)
	}
	resp, err := cl.Post(srv.URL+"/start", "text/plain", strings.NewReader("dummy-body"))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if hits.Load() != 2 {
		t.Fatalf("hits = %d, want 2", hits.Load())
	}
	resp, err = cl.Get(srv.URL + "/loop")
	if resp != nil {
		resp.Body.Close()
	}
	if err == nil || !strings.Contains(err.Error(), "stopped after 10 redirects") {
		t.Fatalf("redirect loop error = %v", err)
	}
}

func TestHeaderClientRejectsOutOfOriginRequest(t *testing.T) {
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
	}))
	defer srv.Close()
	cl, err := headerClient("http://localhost:1", map[string]string{"X-MCP-Key": "dummy"})
	if err != nil {
		t.Fatal(err)
	}
	resp, err := cl.Get(srv.URL)
	if resp != nil {
		resp.Body.Close()
	}
	if err == nil || !strings.Contains(err.Error(), "MCP cross-origin request rejected") || hits.Load() != 0 {
		t.Fatalf("error = %v, hits = %d", err, hits.Load())
	}
}

func TestSameOrigin(t *testing.T) {
	for _, tc := range []struct {
		a, b string
		want bool
	}{
		{"http://EXAMPLE.test/a", "http://example.test:80/b", true},
		{"https://example.test/a", "https://example.test:443/b", true},
		{"http://example.test", "https://example.test:80", false},
		{"https://example.test", "http://example.test:443", false},
		{"http://example.test", "http://sub.example.test", false},
		{"http://example.test:8000", "http://example.test:8001", false},
	} {
		a, _ := url.Parse(tc.a)
		b, _ := url.Parse(tc.b)
		if got := sameOrigin(a, b); got != tc.want {
			t.Errorf("sameOrigin(%q, %q) = %v, want %v", tc.a, tc.b, got, tc.want)
		}
	}
}

func TestResolveHeader(t *testing.T) {
	t.Setenv("CENSYS_API_KEY", "secret-token")
	t.Setenv("EXA_API_KEY", "exa-secret")

	cases := []struct {
		spec    string
		want    string
		wantErr bool
	}{
		{spec: "EXA_API_KEY", want: "exa-secret"},
		{spec: "CENSYS_API_KEY", want: "secret-token"},
		{spec: "Bearer CENSYS_API_KEY", want: "Bearer secret-token"},
		{spec: "Basic CENSYS_API_KEY", want: "Basic secret-token"},
		{spec: "MISSING_VAR", wantErr: true},
		{spec: "Bearer MISSING_VAR", wantErr: true},
	}
	for _, c := range cases {
		got, err := resolveHeader(c.spec)
		if c.wantErr {
			if err == nil {
				t.Errorf("resolveHeader(%q) = %q, want error", c.spec, got)
			}
			continue
		}
		if err != nil {
			t.Errorf("resolveHeader(%q): %v", c.spec, err)
			continue
		}
		if got != c.want {
			t.Errorf("resolveHeader(%q) = %q, want %q", c.spec, got, c.want)
		}
	}
}
