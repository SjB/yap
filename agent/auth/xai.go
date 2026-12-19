// xAI login ("Sign in with xAI"): a Grok subscription pays for requests to the
// OpenAI-compatible Chat endpoint. The flow is the device-authorization grant
// (RFC 8628) documented by xAI — a no-callback, terminal-friendly alternative
// to the ChatGPT browser-redirect flow, so it works over ssh. The client id is
// xAI's shared public client for third-party apps; credentials live in
// xai.json under the config dir.
//
// See https://docs.grok.com/developers.
package auth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"time"

	"boers.email/yap/agent/utils"
)

// RFC 8628 uses a five-second polling interval when the server omits it.
const xaiPollInterval = 5 * time.Second

// URLs are overridable in tests, so they are vars rather than consts.
var (
	xaiDeviceCodeURL = "https://auth.x.ai/oauth2/device/code"
	xaiTokenURL      = "https://auth.x.ai/oauth2/token"
)

const (
	xaiClientID = "b1a00492-073a-47ea-816f-4c329264a828"
	// scope asks for identity, an offline (refresh) grant, and the model
	// API access.
	xaiScope = "openid profile email offline_access grok-cli:access api:access"
	// Use the server's full device-code lifetime when provided.
	xaiDefaultDeviceLifetime = 15 * time.Minute
	// xaiRefreshSkew renews a token this long before it expires, so a turn
	// that starts just under the wire does not die mid-request.
	xaiRefreshSkew = 5 * time.Minute
	// xaiDefaultTokenLifetime backs expires_in when a reply omits it.
	xaiDefaultTokenLifetime = 3600
)

// creds is the stored credential record for one xAI account.
type creds struct {
	Email        string    `json:"email,omitempty"`
	AccessToken  string    `json:"access_token"`
	RefreshToken string    `json:"refresh_token"`
	Expiry       time.Time `json:"expiry"`
	SavedAt      time.Time `json:"saved_at,omitempty"`
}

// xaiPath is the credential file: $XDG_CONFIG_HOME/yap/xai.json, or
// ~/.config/yap/xai.json (see utils.ConfigDir for the XDG rule).
func xaiPath() string {
	return filepath.Join(utils.ConfigDir(), "xai.json")
}

// xaiLoad reads the stored credentials. A missing file is reported as "not
// signed in" so the caller can surface a single actionable message.
func xaiLoad() (*creds, error) {
	data, err := os.ReadFile(xaiPath())
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, fmt.Errorf("not signed in to xAI (run `yap login`)")
		}
		return nil, fmt.Errorf("read %s: %w", xaiPath(), err)
	}
	var c creds
	if err := json.Unmarshal(data, &c); err != nil {
		return nil, fmt.Errorf("parse %s: %w", xaiPath(), err)
	}
	if c.AccessToken == "" || c.RefreshToken == "" {
		return nil, fmt.Errorf("%s is incomplete (run `yap login`)", xaiPath())
	}
	return &c, nil
}

// xaiSave writes the record atomically with owner-only permissions, so a crash
// mid-write cannot leave a truncated credential file behind.
func xaiSave(c *creds) error {
	p := xaiPath()
	if err := os.MkdirAll(filepath.Dir(p), 0o700); err != nil {
		return err
	}
	data, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(p), ".xai.json-*")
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

// xaiNeedsRefresh reports whether the access token is expired or close enough
// to expiry that it must be replaced before use.
func xaiNeedsRefresh(c *creds) bool {
	return c.AccessToken == "" || time.Now().Add(xaiRefreshSkew).After(c.Expiry)
}

// xaiToken returns a valid access token, refreshing it when it is within
// xaiRefreshSkew of expiry. A refresh failure means the stored credential is
// no longer usable, so the error re-hints a fresh `yap login`.
func xaiToken(ctx context.Context) (string, error) {
	c, err := xaiLoad()
	if err != nil {
		return "", err
	}
	if !xaiNeedsRefresh(c) {
		return c.AccessToken, nil
	}
	next, err := xaiRefresh(ctx, c)
	if err != nil {
		return "", fmt.Errorf("%w; run `yap login xai`", err)
	}
	if err := xaiSave(next); err != nil {
		return "", err
	}
	return next.AccessToken, nil
}

// xaiLogin runs the device-code flow and stores the resulting credentials. out
// receives the verification URL and the user code to enter.
func xaiLogin(ctx context.Context, out io.Writer) error {
	form := url.Values{}
	form.Set("client_id", xaiClientID)
	form.Set("scope", xaiScope)
	dev, err := xaiPostForm(ctx, xaiDeviceCodeURL, form)
	if err != nil {
		return err
	}
	if dev.DeviceCode == "" || dev.UserCode == "" || dev.VerificationURI == "" {
		return errors.New("xAI returned an incomplete device response")
	}
	lifetime := xaiDefaultDeviceLifetime
	if dev.ExpiresIn > 0 {
		lifetime = time.Duration(dev.ExpiresIn * float64(time.Second))
	}
	interval := xaiPollInterval
	if dev.Interval > 0 {
		interval = time.Duration(dev.Interval * float64(time.Second))
	}

	uri := dev.VerificationURI
	if dev.VerificationURIComplete != "" {
		uri = dev.VerificationURIComplete
	}
	pollCtx, cancel := context.WithTimeoutCause(ctx, lifetime, errXaiDeviceExpired)
	defer cancel()
	fmt.Fprintf(out, "Go to %s in your browser and enter this code:\n\n  %s\n\nWaiting for browser approval (up to %s; Ctrl-C to cancel)...\n", uri, dev.UserCode, lifetime.Round(time.Second))

	for {
		select {
		case <-pollCtx.Done():
			return context.Cause(pollCtx)
		case <-time.After(interval):
		}
		tok, done, err := pollDeviceCode(pollCtx, dev.DeviceCode)
		if pollCtx.Err() != nil {
			return context.Cause(pollCtx)
		}
		if err != nil {
			return err
		}
		if done {
			return xaiSave(xaiFromToken(tok, ""))
		}
		if tok.Error == "slow_down" {
			// RFC 8628 requires adding five seconds to subsequent polls.
			interval = max(interval+5*time.Second, time.Duration(tok.Interval*float64(time.Second)))
		}
	}
}

var errXaiDeviceExpired = errors.New("xAI device code expired; run `yap login xai` for a new code")

// deviceBody is the shape of a device-authorization and token response. A
// missing refresh_token is meaningful (the server rotated one), so it points.
type deviceBody struct {
	DeviceCode              string  `json:"device_code"`
	UserCode                string  `json:"user_code"`
	VerificationURI         string  `json:"verification_uri"`
	VerificationURIComplete string  `json:"verification_uri_complete"`
	Interval                float64 `json:"interval"`
	ExpiresIn               float64 `json:"expires_in"`
	AccessToken             string  `json:"access_token"`
	RefreshToken            *string `json:"refresh_token"`
	Error                   string  `json:"error"`
	ErrorDescription        string  `json:"error_description"`
}

// pollDeviceCode submits one device-code token request. done is true when a
// token was granted; err reports server or transport errors.
func pollDeviceCode(ctx context.Context, deviceCode string) (deviceBody, bool, error) {
	form := url.Values{}
	form.Set("grant_type", "urn:ietf:params:oauth:grant-type:device_code")
	form.Set("client_id", xaiClientID)
	form.Set("device_code", deviceCode)
	body, err := xaiPostForm(ctx, xaiTokenURL, form)
	if err == nil && body.Error == "" && body.AccessToken != "" {
		return body, true, nil
	}
	switch body.Error {
	case "authorization_pending", "slow_down":
		return body, false, nil
	case "access_denied", "authorization_denied":
		return deviceBody{}, false, errors.New("xAI authorization was denied")
	case "expired_token":
		return deviceBody{}, false, errXaiDeviceExpired
	default:
		if err != nil {
			return deviceBody{}, false, err
		}
		return deviceBody{}, false, errors.New("xAI returned an unexpected device authorization response")
	}
}

// xaiFromToken builds the stored record from a token grant, rotating the
// refresh token when the server returns one.
func xaiFromToken(dev deviceBody, previousRefresh string) *creds {
	refresh := previousRefresh
	if dev.RefreshToken != nil {
		refresh = *dev.RefreshToken
	}
	expiresIn := float64(xaiDefaultTokenLifetime)
	if dev.ExpiresIn > 0 {
		expiresIn = dev.ExpiresIn
	}
	return &creds{
		AccessToken:  dev.AccessToken,
		RefreshToken: refresh,
		Expiry:       time.Now().Add(time.Duration(expiresIn) * time.Second),
		SavedAt:      time.Now(),
	}
}

// xaiRefresh exchanges a refresh token for a fresh access token, rotating the
// refresh token. The caller persists the returned record.
func xaiRefresh(ctx context.Context, old *creds) (*creds, error) {
	form := url.Values{}
	form.Set("grant_type", "refresh_token")
	form.Set("client_id", xaiClientID)
	form.Set("refresh_token", old.RefreshToken)
	body, err := xaiPostForm(ctx, xaiTokenURL, form)
	if err != nil {
		return nil, err
	}
	if body.AccessToken == "" {
		return nil, errors.New("xAI returned an incomplete token response")
	}
	return xaiFromToken(body, old.RefreshToken), nil
}

// xaiPostForm decodes OAuth responses, retaining the body on 4xx responses so
// the device poller can distinguish pending approval from terminal errors.
func xaiPostForm(ctx context.Context, endpoint string, form url.Values) (deviceBody, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, strings.NewReader(form.Encode()))
	if err != nil {
		return deviceBody{}, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return deviceBody{}, err
	}
	defer resp.Body.Close() //nolint:errcheck // best-effort: close on read
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return deviceBody{}, err
	}
	var body deviceBody
	if err := json.Unmarshal(raw, &body); err != nil {
		return deviceBody{}, fmt.Errorf("xAI returned invalid JSON (HTTP %s)", resp.Status)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		if resp.StatusCode < 400 || resp.StatusCode >= 500 {
			body = deviceBody{}
		}
		return body, fmt.Errorf("xAI %s failed (HTTP %s)", endpoint, resp.Status)
	}
	return body, nil
}

var _ Method = (*xai)(nil)

// xai is the Sign in with xAI login: a Grok subscription pays for requests to
// xAI's OpenAI-compatible Chat endpoint. Unlike the ChatGPT flow it uses the
// device-authorization grant, so there is no callback server to listen on.
type xai struct{}

func (xai) Name() string { return "xai" }

func (xai) Login(ctx context.Context, out io.Writer) error { return xaiLogin(ctx, out) }

func (xai) Token(ctx context.Context) (string, error) { return xaiToken(ctx) }

func (xai) ProviderOptions() map[string]any { return nil }

func init() { Register(xai{}) }
