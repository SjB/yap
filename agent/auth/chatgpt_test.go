package auth

import (
	"context"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/oauth2"
)

// provider serves a JWKS holding one RS256 key and signs ID tokens with it,
// standing in for auth.openai.com.
type provider struct{ key *rsa.PrivateKey }

func newProvider(t *testing.T) *provider {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	jwks, err := json.Marshal(map[string]any{"keys": []any{map[string]any{
		"kty": "RSA",
		"use": "sig",
		"alg": "RS256",
		"kid": "test-key",
		"n":   base64.RawURLEncoding.EncodeToString(key.N.Bytes()),
		"e":   base64.RawURLEncoding.EncodeToString(big.NewInt(int64(key.E)).Bytes()),
	}}})
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(jwks)
	}))
	t.Cleanup(srv.Close)
	old := jwksURL
	jwksURL = srv.URL
	t.Cleanup(func() { jwksURL = old })
	return &provider{key: key}
}

// token signs claims with the provider's key, as the token endpoint would.
func (p *provider) token(t *testing.T, claims map[string]any) string {
	t.Helper()
	enc := base64.RawURLEncoding
	header, err := json.Marshal(map[string]string{"alg": "RS256", "typ": "JWT", "kid": "test-key"})
	if err != nil {
		t.Fatal(err)
	}
	payload, err := json.Marshal(claims)
	if err != nil {
		t.Fatal(err)
	}
	signing := enc.EncodeToString(header) + "." + enc.EncodeToString(payload)
	sum := sha256.Sum256([]byte(signing))
	sig, err := rsa.SignPKCS1v15(rand.Reader, p.key, crypto.SHA256, sum[:])
	if err != nil {
		t.Fatal(err)
	}
	return signing + "." + enc.EncodeToString(sig)
}

func TestVerifyIDToken(t *testing.T) {
	p := newProvider(t)
	good := func() map[string]any {
		return map[string]any{
			"iss":   issuer,
			"aud":   "oaiapp_123",
			"sub":   "subject-1",
			"email": "user@example.com",
			"nonce": "n-1",
			"iat":   time.Now().Unix(),
			"exp":   time.Now().Add(5 * time.Minute).Unix(),
		}
	}
	ctx := context.Background()

	who, err := verifyIDToken(ctx, p.token(t, good()), "oaiapp_123", "n-1")
	if err != nil {
		t.Fatalf("valid token rejected: %v", err)
	}
	if who.Subject != "subject-1" || who.Email != "user@example.com" {
		t.Errorf("identity = %+v, want subject/email from the token", who)
	}

	// aud may be an array of audiences rather than a single string.
	claims := good()
	claims["aud"] = []string{"other", "oaiapp_123"}
	if _, err := verifyIDToken(ctx, p.token(t, claims), "oaiapp_123", "n-1"); err != nil {
		t.Errorf("array audience rejected: %v", err)
	}

	for name, tc := range map[string]struct {
		claims   func() map[string]any
		clientID string
		nonce    string
	}{
		"wrong nonce":    {good, "oaiapp_123", "n-2"},
		"wrong audience": {good, "oaiapp_999", "n-1"},
		"wrong issuer": {func() map[string]any {
			c := good()
			c["iss"] = "https://evil.example"
			return c
		}, "oaiapp_123", "n-1"},
		"expired": {func() map[string]any {
			c := good()
			c["exp"] = time.Now().Add(-time.Minute).Unix()
			return c
		}, "oaiapp_123", "n-1"},
		"no expiry": {func() map[string]any {
			c := good()
			delete(c, "exp")
			return c
		}, "oaiapp_123", "n-1"},
		"no subject": {func() map[string]any {
			c := good()
			delete(c, "sub")
			return c
		}, "oaiapp_123", "n-1"},
	} {
		if _, err := verifyIDToken(ctx, p.token(t, tc.claims()), tc.clientID, tc.nonce); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}

	// A token signed by a key the published key set does not hold.
	impostor, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := verifyIDToken(ctx, (&provider{key: impostor}).token(t, good()), "oaiapp_123", "n-1"); err == nil {
		t.Error("token signed by an unknown key accepted")
	}

	if _, err := verifyIDToken(ctx, strings.Join([]string{"a", "b"}, "."), "oaiapp_123", "n-1"); err == nil {
		t.Error("two-segment token accepted")
	}
}

func TestNeedsRefresh(t *testing.T) {
	fresh := &Creds{AccessToken: "tok", Expiry: time.Now().Add(time.Hour)}
	if needsRefresh(fresh) {
		t.Error("token valid for an hour should not refresh")
	}
	expiring := &Creds{AccessToken: "tok", Expiry: time.Now().Add(time.Minute)}
	if !needsRefresh(expiring) {
		t.Error("token expiring inside the refresh margin should refresh")
	}
	if !needsRefresh(&Creds{Expiry: time.Now().Add(time.Hour)}) {
		t.Error("a record without an access token should refresh")
	}
}

func TestSaveUsesPrivateUniqueTemp(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	p := Path()
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		t.Fatal(err)
	}
	victim := filepath.Join(filepath.Dir(p), "victim")
	if err := os.WriteFile(victim, []byte("untouched"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(victim, p+".tmp"); err != nil {
		t.Fatal(err)
	}
	c := &Creds{ClientID: "client", RefreshToken: "refresh", AccessToken: "access"}
	if err := save(c); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(victim)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "untouched" {
		t.Fatalf("predictable temp symlink target changed: %q", got)
	}
	info, err := os.Stat(p)
	if err != nil {
		t.Fatal(err)
	}
	if mode := info.Mode().Perm(); mode != 0o600 {
		t.Fatalf("credential mode = %04o, want 0600", mode)
	}
	if _, err := os.Lstat(p + ".tmp"); err != nil {
		t.Fatalf("legacy predictable temp disappeared: %v", err)
	}
}

func TestNewHostID(t *testing.T) {
	id, err := newHostID()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(id, "urn:uuid:") || len(id) != len("urn:uuid:")+36 {
		t.Errorf("host id %q is not a urn:uuid: UUID", id)
	}
	if id[len("urn:uuid:")+14] != '4' { // version nibble: third group starts at 14
		t.Errorf("host id %q is not a version 4 UUID", id)
	}
}

// syncBuffer lets a goroutine write progress lines while the test reads them.
type syncBuffer struct {
	mu sync.Mutex
	strings.Builder
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.Builder.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.Builder.String()
}

// TestLogin walks a full sign-in against local servers: the authorization URL
// it prints, the dynamic client id in the callback, the code exchange, and the
// saved record.
func TestLogin(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	p := newProvider(t)

	// The token endpoint sees the exchange; the nonce is only known once the
	// test has read the authorization URL.
	var mu sync.Mutex
	var form url.Values
	nonce := ""
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if err := r.ParseForm(); err != nil {
			t.Error(err)
		}
		mu.Lock()
		form = r.PostForm
		n := nonce
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprintf(w, `{"access_token":"at","refresh_token":"rt","token_type":"Bearer","expires_in":3600,"scope":%q,"id_token":%q}`,
			scope, p.token(t, map[string]any{
				"iss": issuer, "aud": "oaiapp_new", "sub": "subject-1",
				"email": "user@example.com", "nonce": n,
				"iat": time.Now().Unix(), "exp": time.Now().Add(5 * time.Minute).Unix(),
			}))
	}))
	defer srv.Close()
	old := endpoint
	endpoint = oauth2.Endpoint{AuthURL: srv.URL + "/authorize", TokenURL: srv.URL + "/token", AuthStyle: oauth2.AuthStyleInParams}
	t.Cleanup(func() { endpoint = old })

	var out syncBuffer
	done := make(chan error, 1)
	go func() { done <- login(context.Background(), &out) }()

	authURL := ""
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline) && authURL == ""; {
		if s := out.String(); strings.Contains(s, "\n\n  http") {
			start := strings.Index(s, "http")
			if end := strings.Index(s[start:], "\n"); end > 0 {
				authURL = s[start : start+end]
			}
		}
		time.Sleep(5 * time.Millisecond)
	}
	if authURL == "" {
		t.Fatalf("no authorization URL printed:\n%s", out.String())
	}
	u, err := url.Parse(authURL)
	if err != nil {
		t.Fatal(err)
	}
	q := u.Query()
	for _, key := range []string{"ext_agent_host_id", "resource", "state", "nonce", "code_challenge"} {
		if q.Get(key) == "" {
			t.Errorf("authorization URL is missing %s: %s", key, authURL)
		}
	}
	if got := q.Get("code_challenge_method"); got != "S256" {
		t.Errorf("code_challenge_method = %q, want S256", got)
	}
	if got := q.Get("agent_name_hint"); got != appName {
		t.Errorf("a first registration should hint the app name, got %q", got)
	}
	if got := q.Get("scope"); got != scope {
		t.Errorf("scope = %q, want %q", got, scope)
	}
	mu.Lock()
	nonce = q.Get("nonce")
	mu.Unlock()

	// The browser's leg: the callback carries the code and the issued client id.
	callback := q.Get("redirect_uri") + "?code=the-code&state=" + url.QueryEscape(q.Get("state")) + "&client_id=oaiapp_new"
	resp, err := http.Get(callback) //nolint:noctx // test
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close() //nolint:errcheck // test
	if err := <-done; err != nil {
		t.Fatalf("login: %v", err)
	}

	// The exchange must present the issued client id, the loopback redirect and
	// a PKCE verifier matching the challenge sent in the authorization URL.
	mu.Lock()
	exchanged := form
	mu.Unlock()
	for key, want := range map[string]string{
		"grant_type":   "authorization_code",
		"client_id":    "oaiapp_new",
		"code":         "the-code",
		"redirect_uri": q.Get("redirect_uri"),
		"resource":     resource,
	} {
		if got := exchanged.Get(key); got != want {
			t.Errorf("exchange %s = %q, want %q", key, got, want)
		}
	}
	if verifier := exchanged.Get("code_verifier"); oauth2.S256ChallengeFromVerifier(verifier) != q.Get("code_challenge") {
		t.Errorf("code_verifier does not match the challenge: %q", verifier)
	}

	c, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	if c.ClientID != "oaiapp_new" || c.Subject != "subject-1" || c.Email != "user@example.com" {
		t.Errorf("saved record = %+v, want the issued client id and verified identity", c)
	}
	if c.HostID != q.Get("ext_agent_host_id") || !strings.HasPrefix(c.HostID, "urn:uuid:") {
		t.Errorf("saved host id %q does not match the one sent for registration", c.HostID)
	}
	if c.AccessToken != "at" || c.RefreshToken != "rt" || needsRefresh(c) {
		t.Errorf("saved record = %+v, want the exchanged token set", c)
	}
	if c.IDToken == "" || c.SavedAt.IsZero() {
		t.Errorf("saved record lost the id token or its timestamp: %+v", c)
	}
}
