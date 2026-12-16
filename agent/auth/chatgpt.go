// ChatGPT plan login ("Sign in with ChatGPT", or SIWC): a ChatGPT Plus/Pro
// plan pays for requests Yap sends to the public Responses API, so no
// pay-per-token key is involved. The flow is the documented open-source one:
// PKCE + a loopback callback, dynamic client registration on first sign-in (no
// client secret, no partner approval), and a rotating refresh token kept under
// the user's config dir.
//
// See https://developers.openai.com/siwc/token-sharing-open-source.
package auth

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"boers.email/yap/agent/utils"
	"github.com/coreos/go-oidc/v3/oidc"
	"golang.org/x/oauth2"
)

const (
	issuer          = "https://auth.openai.com"
	resource        = "https://api.openai.com/v1"
	callbackPath    = "/auth/callback"
	callbackPort    = "1455"
	appName         = "yap"
	dynamicClientID = "dynamic_agent_client"
	loginTimeout    = 5 * time.Minute
	// scope asks for identity, an offline (refresh) grant, and ChatGPT plan
	// usage on the public Responses API.
	scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
	// refreshMargin renews a token this long before it expires, so a turn that
	// starts just under the wire does not die mid-request.
	refreshMargin = 5 * time.Minute
)

// endpoint is OpenAI's OAuth configuration. AuthStyleInParams keeps the client
// id in the form body, which is where the token endpoint reads the issued id:
// this is a public client with no secret.
var endpoint = oauth2.Endpoint{
	AuthURL:   issuer + "/api/accounts/authorize",
	TokenURL:  issuer + "/api/accounts/oauth/token",
	AuthStyle: oauth2.AuthStyleInParams,
}

// jwksURL is where OpenAI publishes the ID-token signing keys. A var rather
// than a const so a test can serve its own key set.
var jwksURL = issuer + "/.well-known/jwks.json"

// Creds is the stored credential record for one ChatGPT account registration.
type Creds struct {
	Email        string    `json:"email,omitempty"`
	Subject      string    `json:"subject,omitempty"`
	ClientID     string    `json:"client_id"`
	HostID       string    `json:"ext_agent_host_id"`
	IDToken      string    `json:"id_token,omitempty"`
	AccessToken  string    `json:"access_token"`
	RefreshToken string    `json:"refresh_token"`
	Expiry       time.Time `json:"expiry"`
	SavedAt      time.Time `json:"saved_at,omitempty"`
	Scopes       []string  `json:"scopes,omitempty"`
}

// Path is the credential file: $XDG_CONFIG_HOME/yap/chatgpt.json, or
// ~/.config/yap/chatgpt.json (see utils.ConfigDir for the XDG rule).
func Path() string {
	return filepath.Join(utils.ConfigDir(), "chatgpt.json")
}

// Load reads the stored credentials. A missing file is reported as "not signed
// in" so the caller can surface a single actionable message.
func Load() (*Creds, error) {
	data, err := os.ReadFile(Path())
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("not signed in to ChatGPT (run `yap login`)")
		}
		return nil, fmt.Errorf("read %s: %w", Path(), err)
	}
	var c Creds
	if err := json.Unmarshal(data, &c); err != nil {
		return nil, fmt.Errorf("parse %s: %w", Path(), err)
	}
	if c.RefreshToken == "" || c.ClientID == "" {
		return nil, fmt.Errorf("%s is incomplete (run `yap login`)", Path())
	}
	return &c, nil
}

// save writes the record atomically with owner-only permissions, so a crash
// mid-write cannot leave a truncated credential file behind.
func save(c *Creds) error {
	p := Path()
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(p), ".chatgpt.json-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer func() { _ = os.Remove(tmpName) }()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(append(data, '\n')); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, p); err != nil {
		return err
	}
	return nil
}

// token returns a valid access token, refreshing it when it is within
// refreshMargin of expiry.
func token(ctx context.Context) (string, error) {
	c, err := Load()
	if err != nil {
		return "", err
	}
	if !needsRefresh(c) {
		return c.AccessToken, nil
	}
	next, err := refresh(ctx, c)
	if err != nil {
		return "", err
	}
	if err := save(next); err != nil {
		return "", err
	}
	return next.AccessToken, nil
}

func needsRefresh(c *Creds) bool {
	return c.AccessToken == "" || time.Now().Add(refreshMargin).After(c.Expiry)
}

// login runs the browser sign-in and stores the resulting credentials. out
// receives the authorization URL and progress lines; the browser must be
// opened by the user (Yap runs in a terminal, possibly over ssh).
func login(ctx context.Context, out io.Writer) error {
	prev, _ := Load() // a re-login reuses the issued client id and host id

	clientID, hostID := dynamicClientID, ""
	var idHint, emailHint string
	if prev != nil {
		hostID = prev.HostID
		if prev.ClientID != "" && prev.ClientID != dynamicClientID {
			clientID, idHint, emailHint = prev.ClientID, prev.IDToken, prev.Email
		}
	}
	if hostID == "" {
		var err error
		if hostID, err = newHostID(); err != nil {
			return err
		}
	}

	// The verifier stays here: the authorization URL carries only its S256
	// challenge, and the code exchange redeems it with the verifier itself.
	verifier := oauth2.GenerateVerifier()
	state, err := randomToken(16)
	if err != nil {
		return err
	}
	nonce, err := randomToken(16)
	if err != nil {
		return err
	}

	ln, err := listen()
	if err != nil {
		return err
	}
	defer ln.Close() //nolint:errcheck // best-effort
	cfg := &oauth2.Config{
		ClientID:    clientID,
		RedirectURL: fmt.Sprintf("http://127.0.0.1:%d%s", ln.Addr().(*net.TCPAddr).Port, callbackPath),
		Endpoint:    endpoint,
		Scopes:      strings.Fields(scope),
	}

	q := []oauth2.AuthCodeOption{
		oidc.Nonce(nonce),
		oauth2.SetAuthURLParam("ext_agent_host_id", hostID),
		oauth2.SetAuthURLParam("resource", resource),
		oauth2.S256ChallengeOption(verifier),
	}
	// agent_name_hint is a first-registration hint only; a reauthorization
	// carries the retained identity instead.
	if clientID == dynamicClientID {
		q = append(q, oauth2.SetAuthURLParam("agent_name_hint", appName))
	} else {
		if idHint != "" {
			q = append(q, oauth2.SetAuthURLParam("id_token_hint", idHint))
		}
		if emailHint != "" {
			q = append(q, oauth2.SetAuthURLParam("login_hint", emailHint))
		}
	}

	fmt.Fprintf(out, "Open this URL in your browser and approve access:\n\n  %s\n\n", cfg.AuthCodeURL(state, q...))
	fmt.Fprintf(out, "Waiting for the callback on %s ...\n", cfg.RedirectURL)

	cb, err := waitForCallback(ctx, ln, state)
	if err != nil {
		return err
	}
	// Dynamic registration issues the client id on the callback, and the code
	// exchange must present it. The dynamic placeholder then means the server
	// returned nothing, which is an incomplete registration.
	if cb.IssuedClientID != "" && cb.IssuedClientID != dynamicClientID {
		cfg.ClientID = cb.IssuedClientID
	}
	if cfg.ClientID == dynamicClientID {
		return errors.New("registration did not return a client id; run `yap login` again")
	}

	tok, err := cfg.Exchange(ctx, cb.Code,
		oauth2.VerifierOption(verifier),
		oauth2.SetAuthURLParam("resource", resource))
	if err != nil {
		return tokenError(err)
	}
	if tok.RefreshToken == "" {
		return errors.New("token endpoint returned no refresh token")
	}
	idToken, _ := tok.Extra("id_token").(string)
	scopes, _ := tok.Extra("scope").(string)
	creds := tokenCreds(tok.AccessToken, tok.RefreshToken, idToken, scopes, int(tok.ExpiresIn))
	who, err := verifyIDToken(ctx, creds.IDToken, cfg.ClientID, nonce)
	if err != nil {
		return err
	}
	creds.ClientID, creds.HostID = cfg.ClientID, hostID
	creds.Subject, creds.Email = who.Subject, who.Email
	if err := save(creds); err != nil {
		return err
	}
	fmt.Fprintf(out, "Signed in as %s (ChatGPT plan usage enabled).\n", creds.Email)
	return nil
}

// Listen on the documented port, falling back to any free port: only the port
// may vary, the scheme/host/path are fixed.
func listen() (net.Listener, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:"+callbackPort)
	if err == nil {
		return ln, nil
	}
	return net.Listen("tcp", "127.0.0.1:0")
}

type callback struct {
	Code           string
	IssuedClientID string
}

// waitForCallback serves exactly one authorization callback and validates the
// state it echoes back.
func waitForCallback(ctx context.Context, ln net.Listener, state string) (*callback, error) {
	type result struct {
		cb  callback
		err error
	}
	ch := make(chan result, 1)

	mux := http.NewServeMux()
	mux.HandleFunc(callbackPath, func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		var res result
		switch {
		case q.Get("error") != "":
			res.err = fmt.Errorf("authorization denied: %s %s", q.Get("error"), q.Get("error_description"))
		case q.Get("state") != state:
			res.err = errors.New("authorization callback state mismatch")
		case q.Get("code") == "":
			res.err = errors.New("authorization callback carried no code")
		default:
			res.cb = callback{Code: q.Get("code"), IssuedClientID: q.Get("client_id")}
		}
		select {
		case ch <- res:
		default: // a duplicate callback (page reload): the first one counts
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		msg := "<p>Signed in to yap. You can close this tab."
		if res.err != nil {
			msg = "<p>Sign-in failed. Return to the terminal for the reason."
		}
		_, _ = io.WriteString(w, "<!doctype html><title>yap</title>"+msg)
	})

	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		if err := srv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
			select {
			case ch <- result{err: err}:
			default:
			}
		}
	}()
	defer func() {
		// Shutdown (not Close) so the browser still receives the confirmation
		// page from the handler above.
		shut, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = srv.Shutdown(shut)
	}()

	ctx, cancel := context.WithTimeout(ctx, loginTimeout)
	defer cancel()
	select {
	case <-ctx.Done():
		return nil, fmt.Errorf("sign-in timed out: %w", ctx.Err())
	case res := <-ch:
		if res.err != nil {
			return nil, res.err
		}
		return &res.cb, nil
	}
}

// tokenEndpointError retains the server diagnostic and its OAuth error code.
// Both token paths report failures this way, so a caller can match on the code
// without losing what the server said.
type tokenEndpointError struct {
	status string
	body   string
	code   string
}

func (e *tokenEndpointError) Error() string {
	return fmt.Sprintf("token endpoint: HTTP %s: %s", e.status, e.body)
}

// tokenError keeps an oauth2 token failure's diagnostic, which the library's
// own message drops for a JSON error body.
func tokenError(err error) error {
	var re *oauth2.RetrieveError
	if !errors.As(err, &re) || re.Response == nil {
		return err
	}
	return &tokenEndpointError{
		status: re.Response.Status,
		body:   strings.TrimSpace(string(re.Body)),
		code:   errorCode(re.Body),
	}
}

// errorCode reads the OAuth error code, which OpenAI sometimes nests under an
// object ("error": {"code": ...}).
func errorCode(body []byte) string {
	var outer struct {
		Error json.RawMessage `json:"error"`
	}
	if json.Unmarshal(body, &outer) != nil {
		return ""
	}
	var code string
	if json.Unmarshal(outer.Error, &code) == nil {
		return code
	}
	var nested struct {
		Code string `json:"code"`
	}
	if json.Unmarshal(outer.Error, &nested) == nil {
		return nested.Code
	}
	return ""
}

// tokenCreds builds the stored record from a token-endpoint reply's token
// fields; the caller fills in the registration identity afterwards.
func tokenCreds(accessToken, refreshToken, idToken, scope string, expiresIn int) *Creds {
	if expiresIn <= 0 {
		expiresIn = 3600 // documented access-token lifetime
	}
	return &Creds{
		AccessToken:  accessToken,
		RefreshToken: refreshToken,
		IDToken:      idToken,
		Expiry:       time.Now().Add(time.Duration(expiresIn) * time.Second),
		SavedAt:      time.Now(),
		Scopes:       strings.Fields(scope),
	}
}

// refresh replaces an expired token set. The refresh token rotates on every
// use, so the caller must persist the returned record. The form is posted here
// rather than through oauth2's token source, which sends no `resource`
// parameter: the documented refresh requires it, and it also fixes the
// audience of the new access token.
func refresh(ctx context.Context, old *Creds) (*Creds, error) {
	body, err := postToken(ctx, url.Values{
		"grant_type":    {"refresh_token"},
		"client_id":     {old.ClientID},
		"refresh_token": {old.RefreshToken},
		"resource":      {resource},
	})
	if err != nil {
		var endpoint *tokenEndpointError
		if errors.As(err, &endpoint) {
			switch endpoint.code {
			case "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused":
				return nil, fmt.Errorf("ChatGPT session is no longer renewable; run `yap login chatgpt`: %w", err)
			}
		}
		return nil, err
	}
	var tok struct {
		AccessToken  string `json:"access_token"`
		RefreshToken string `json:"refresh_token"`
		ExpiresIn    int    `json:"expires_in"`
		Scope        string `json:"scope"`
	}
	if err := json.Unmarshal(body, &tok); err != nil {
		return nil, fmt.Errorf("parse token response: %w", err)
	}
	if tok.AccessToken == "" {
		return nil, errors.New("token endpoint returned no access token")
	}
	if tok.RefreshToken == "" {
		tok.RefreshToken = old.RefreshToken // a reply that grants none keeps the presented one
	}
	// The reply carries no new id_token, and omits the scope unless the grant
	// narrowed.
	next := tokenCreds(tok.AccessToken, tok.RefreshToken, old.IDToken, tok.Scope, tok.ExpiresIn)
	next.Email, next.Subject = old.Email, old.Subject
	next.ClientID, next.HostID = old.ClientID, old.HostID
	if len(next.Scopes) == 0 {
		next.Scopes = old.Scopes
	}
	return next, nil
}

// postToken posts a form to the token endpoint and returns the JSON body.
func postToken(ctx context.Context, form url.Values) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint.TokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close() //nolint:errcheck // best-effort: close on read
	body, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != http.StatusOK {
		return nil, &tokenEndpointError{status: resp.Status, body: strings.TrimSpace(string(body)), code: errorCode(body)}
	}
	return body, nil
}

// identity is the part of the ID token this package keeps.
type identity struct {
	Subject string
	Email   string
}

// verifyIDToken validates the ID token against OpenAI's published keys and
// binds it to this sign-in attempt. go-oidc checks the signature, issuer,
// audience and expiry; the nonce check is ours, because the library does not
// compare it.
func verifyIDToken(ctx context.Context, idToken, clientID, nonce string) (*identity, error) {
	keys := oidc.NewRemoteKeySet(ctx, jwksURL)
	verifier := oidc.NewVerifier(issuer, keys, &oidc.Config{ClientID: clientID})
	tok, err := verifier.Verify(ctx, idToken)
	if err != nil {
		return nil, fmt.Errorf("ID token: %w", err)
	}
	if tok.Nonce != nonce {
		return nil, errors.New("ID token nonce does not match this sign-in")
	}
	if tok.Subject == "" {
		return nil, errors.New("ID token has no subject")
	}
	var claims struct {
		Email string `json:"email"`
	}
	if err := tok.Claims(&claims); err != nil {
		return nil, fmt.Errorf("ID token claims: %w", err)
	}
	return &identity{Subject: tok.Subject, Email: claims.Email}, nil
}

// newHostID returns the stable per-installation agent host id: a UUIDv4 in the
// documented urn:uuid: form. It is an identifier, not a credential.
func newHostID() (string, error) {
	b, err := randomBytes(16)
	if err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0f) | 0x40 // version 4
	b[8] = (b[8] & 0x3f) | 0x80 // variant 10
	return fmt.Sprintf("urn:uuid:%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}

func randomToken(n int) (string, error) {
	b, err := randomBytes(n)
	if err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(b), nil
}

func randomBytes(n int) ([]byte, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return nil, fmt.Errorf("read random bytes: %w", err)
	}
	return b, nil
}

// chatGPT is the Sign in with ChatGPT login: a ChatGPT Plus/Pro plan pays for
// requests to the public Responses API. That route keeps no server-side state,
// so every request must set store=false, which ProviderOptions reports to the
// adapter.
type chatGPT struct{}

func (chatGPT) Name() string { return "chatgpt" }

func (chatGPT) Login(ctx context.Context, out io.Writer) error { return login(ctx, out) }

func (chatGPT) Token(ctx context.Context) (string, error) { return token(ctx) }

func (chatGPT) ProviderOptions() map[string]any { return map[string]any{"store": false} }

func init() { Register(chatGPT{}) }
