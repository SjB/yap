package auth

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// test-only URL overrides so tests point at the httptest server instead of the
// real xAI endpoints.
func setXaiDeviceURL(u string) { xaiDeviceCodeURL = u + "/device" }
func setXaiTokenURL(u string)  { xaiTokenURL = u + "/token" }

func TestXaiToken(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	originalClient := http.DefaultClient
	defer func() { http.DefaultClient = originalClient }()

	t.Run("expired refreshes and stores", func(t *testing.T) {
		var calls int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			atomic.AddInt32(&calls, 1)
			// The first refresh carries the client's refresh token; the
			// rotation is confirmed only by the rotated record on disk, so the
			// body need not echo anything new.
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `{"access_token":"fresh-access-token","refresh_token":"fresh-refresh-token","expires_in":3600}`)
		}))
		defer srv.Close()
		setXaiTokenURL(srv.URL)

		if err := xaiSave(&creds{
			AccessToken:  "initial-access-token",
			RefreshToken: "initial-refresh-token",
			Expiry:       time.Now().Add(-time.Hour),
		}); err != nil {
			t.Fatal(err)
		}
		token, err := xaiToken(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		if token != "fresh-access-token" {
			t.Fatalf("token = %q, want fresh-access-token", token)
		}
		got, err := xaiLoad()
		if err != nil {
			t.Fatal(err)
		}
		if got.AccessToken != "fresh-access-token" || got.RefreshToken != "fresh-refresh-token" {
			t.Fatalf("stored creds = %+v", got)
		}
		if atomic.LoadInt32(&calls) != 1 {
			t.Fatalf("expected exactly one token call, got %d", calls)
		}
	})

	t.Run("not yet expired does not refresh", func(t *testing.T) {
		var calls int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			atomic.AddInt32(&calls, 1)
			fmt.Fprint(w, `{"access_token":"kept-access-token","refresh_token":"kept-refresh-token","expires_in":3600}`)
		}))
		defer srv.Close()
		setXaiTokenURL(srv.URL)

		_ = xaiSave(&creds{
			AccessToken:  "kept-access-token",
			RefreshToken: "kept-refresh-token",
			Expiry:       time.Now().Add(time.Hour),
		})
		token, err := xaiToken(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		if token != "kept-access-token" {
			t.Fatalf("token = %q, want kept-access-token", token)
		}
		if n := atomic.LoadInt32(&calls); n != 0 {
			t.Fatalf("expected no token calls, got %d", n)
		}
	})

	t.Run("bad refresh re-hints login", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprint(w, `{"error":"invalid_refresh_token"}`)
		}))
		defer srv.Close()
		setXaiTokenURL(srv.URL)

		_ = xaiSave(&creds{
			AccessToken:  "initial-access-token",
			RefreshToken: "initial-refresh-token",
			Expiry:       time.Now().Add(-time.Hour),
		})
		_, err := xaiToken(context.Background())
		if err == nil {
			t.Fatal("expected error")
		}
		if !strings.Contains(err.Error(), "yap login xai") {
			t.Fatalf("missing login hint: %v", err)
		}
		// The stored credential must not have been clobbered by the failure.
		got, err := xaiLoad()
		if err != nil {
			t.Fatal(err)
		}
		if got.AccessToken != "initial-access-token" || got.RefreshToken != "initial-refresh-token" {
			t.Fatalf("stored creds mutated: %+v", got)
		}
	})
}

func TestXaiLogin(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	originalClient := http.DefaultClient
	defer func() { http.DefaultClient = originalClient }()

	t.Run("waits for browser approval", func(t *testing.T) {
		var polls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			if r.URL.Path == "/device" {
				fmt.Fprint(w, `{"device_code":"DEV","user_code":"ABCD","verification_uri":"https://x/verify","verification_uri_complete":"https://x/verify?code=ABCD","interval":0.001,"expires_in":1800}`)
				return
			}
			if polls.Add(1) <= 3 {
				w.WriteHeader(http.StatusBadRequest)
				fmt.Fprint(w, `{"error":"authorization_pending"}`)
				return
			}
			fmt.Fprint(w, `{"access_token":"login-access-token","refresh_token":"login-refresh-token","expires_in":3600}`)
		}))
		defer srv.Close()
		setXaiDeviceURL(srv.URL)
		setXaiTokenURL(srv.URL)

		var out strings.Builder
		err := xaiLogin(context.Background(), &out)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out.String(), "https://x/verify?code=ABCD") || !strings.Contains(out.String(), "up to 30m") {
			t.Fatalf("missing prompt or full approval window: %q", out.String())
		}
		if got := polls.Load(); got != 4 {
			t.Fatalf("got %d polls, want three pending responses and one approval", got)
		}
		creds, err := xaiLoad()
		if err != nil {
			t.Fatal(err)
		}
		if creds.AccessToken != "login-access-token" {
			t.Fatalf("stored token = %q", creds.AccessToken)
		}
	})

	t.Run("granted without complete uri falls back", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if strings.Contains(r.URL.Path, "device") {
				w.Header().Set("Content-Type", "application/json")
				fmt.Fprint(w, `{"device_code":"DEV","user_code":"WXYZ","verification_uri":"https://x/verify","interval":0.001,"expires_in":30}`)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `{"access_token":"login-access-token","refresh_token":"login-refresh-token","expires_in":3600}`)
		}))
		defer srv.Close()
		setXaiDeviceURL(srv.URL)
		setXaiTokenURL(srv.URL)

		var out strings.Builder
		err := xaiLogin(context.Background(), &out)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out.String(), "WXYZ") {
			t.Fatalf("missing user code: %q", out.String())
		}
	})

	t.Run("slow_down widens the interval", func(t *testing.T) {
		var calls int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if strings.Contains(r.URL.Path, "device") {
				w.Header().Set("Content-Type", "application/json")
				fmt.Fprint(w, `{"device_code":"DEV","user_code":"ABCD","verification_uri":"https://x/verify","interval":0.001,"expires_in":60}`)
				return
			}
			atomic.AddInt32(&calls, 1)
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprint(w, `{"error":"slow_down"}`)
		}))
		defer srv.Close()
		setXaiDeviceURL(srv.URL)
		setXaiTokenURL(srv.URL)

		ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
		defer cancel()
		var out strings.Builder
		err := xaiLogin(ctx, &out)
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("got %v, want caller deadline while waiting after slow_down", err)
		}
		if got := atomic.LoadInt32(&calls); got != 1 {
			t.Fatalf("got %d polls, want one before the five-second backoff", got)
		}
	})

	t.Run("timeout", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if strings.Contains(r.URL.Path, "device") {
				w.Header().Set("Content-Type", "application/json")
				fmt.Fprint(w, `{"device_code":"DEV","user_code":"ABCD","verification_uri":"https://x/verify","expires_in":0.05}`)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `{"error":"authorization_pending"}`)
		}))
		defer srv.Close()
		setXaiDeviceURL(srv.URL)
		setXaiTokenURL(srv.URL)

		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		defer cancel()
		var out strings.Builder
		if err := xaiLogin(ctx, &out); !errors.Is(err, errXaiDeviceExpired) {
			t.Fatalf("got %v, want device expiry before the caller deadline", err)
		}
	})

	t.Run("denied", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if strings.Contains(r.URL.Path, "device") {
				w.Header().Set("Content-Type", "application/json")
				fmt.Fprint(w, `{"device_code":"DEV","user_code":"ABCD","verification_uri":"https://x/verify","interval":0.001,"expires_in":30}`)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			fmt.Fprint(w, `{"error":"access_denied"}`)
		}))
		defer srv.Close()
		setXaiDeviceURL(srv.URL)
		setXaiTokenURL(srv.URL)

		var out strings.Builder
		loginErr := xaiLogin(context.Background(), &out)
		if loginErr == nil {
			t.Fatal("expected denial error")
		}
		if !strings.Contains(loginErr.Error(), "denied") {
			t.Fatalf("missing denial: %v", loginErr)
		}
	})

	t.Run("server error surfaces", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusInternalServerError)
			fmt.Fprint(w, `{"error":"server_error"}`)
		}))
		defer srv.Close()
		setXaiDeviceURL(srv.URL)

		var out strings.Builder
		loginErr := xaiLogin(context.Background(), &out)
		if loginErr == nil {
			t.Fatal("expected server error")
		}
		if !strings.Contains(loginErr.Error(), "500") && !strings.Contains(loginErr.Error(), "server_error") {
			t.Fatalf("lost server diagnostic: %v", loginErr)
		}
	})

	t.Run("not signed in loads hint", func(t *testing.T) {
		// Ensure no prior subtest left a credential on disk.
		_ = os.Remove(xaiPath())
		if _, err := xaiToken(context.Background()); err == nil {
			t.Fatal("expected error")
		} else if !strings.Contains(err.Error(), "yap login") {
			t.Fatalf("missing login hint: %v", err)
		}
	})
}

func TestXaiMethodInterface(t *testing.T) {
	m := xai{}
	if m.Name() != "xai" {
		t.Fatalf("Name() = %q", m.Name())
	}
	if m.ProviderOptions() != nil {
		t.Fatal("ProviderOptions should be nil")
	}
}
