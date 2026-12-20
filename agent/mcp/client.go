package mcp

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"syscall"

	sdk "github.com/modelcontextprotocol/go-sdk/mcp"

	"boers.email/yap/agent/wire"
)

// protocolVersion pins negotiation to a revision every tools-only server
// supports. The SDK defaults to 2026-07-28, which probes with server/discover
// before falling back to initialize; older stdio servers that silently ignore
// discover can stall that probe. Nothing Yap needs lives in the newer
// revisions, so pinning to 2025-11-25 skips the probe entirely.
const protocolVersion = "2025-11-25"

// serverClient is what the Manager needs from one connected server. The SDK
// client below is the only production implementation; tests substitute a fake
// through Manager.dial.
type serverClient interface {
	listTools(context.Context) ([]Tool, error)
	callTool(context.Context, string, json.RawMessage) (Result, error)
	close() error
}

// dialServer connects to one MCP server by name using the official Go SDK.
func dialServer(ctx context.Context, name string, cfg ServerConfig) (serverClient, error) {
	transport, err := selectTransport(cfg)
	if err != nil {
		return nil, err
	}
	var t sdk.Transport
	var cmd *exec.Cmd
	switch transport {
	case "stdio":
		cmd = exec.Command(cfg.Command, cfg.Args...)
		cmd.Dir = cfg.Cwd
		env, err := buildServerEnv(cfg)
		if err != nil {
			return nil, err
		}
		cmd.Env = env
		cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
		t = &sdk.CommandTransport{Command: cmd}
	case "http":
		headers := map[string]string{}
		for name, spec := range cfg.Headers {
			v, err := resolveHeader(spec)
			if err != nil {
				return nil, fmt.Errorf("header %q: %w", name, err)
			}
			headers[name] = v
		}
		httpClient, err := headerClient(cfg.URL, headers)
		if err != nil {
			return nil, err
		}
		t = &sdk.StreamableClientTransport{
			Endpoint:             cfg.URL,
			DisableStandaloneSSE: true, // tools are request/response; no server push needed
			HTTPClient:           httpClient,
		}
	}

	cl := sdk.NewClient(&sdk.Implementation{Name: "yap", Version: "1"}, &sdk.ClientOptions{
		// A server's elicitation request (ssh-mcp's Run/Deny for a destructive
		// or privileged command, for example) is routed through the same human
		// approval the guard gate uses, so the model can never auto-answer it.
		ElicitationHandler: func(ctx context.Context, req *sdk.ElicitRequest) (*sdk.ElicitResult, error) {
			return elicitApproval(name, req)
		},
	})
	sess, err := cl.Connect(ctx, t, &sdk.ClientSessionOptions{ProtocolVersion: protocolVersion})
	if err != nil {
		return nil, err
	}
	c := &client{session: sess}
	if transport == "stdio" {
		// Track the subprocess so close can sweep any remaining group.
		c.cmd = cmd
	}
	return c, nil
}

// elicitApproval answers an MCP server's elicitation request by routing it
// through the same human Run/Deny approval the guard gate uses. The server's
// message (ssh-mcp's gated command plus its host and command class) is what
// the human reads; approve maps to the protocol's "accept", deny to
// "decline", and any failure to ask (no serve process, timeout, turn
// cancelled) is returned as an error so the server refuses the command — the
// gate fails closed.
func elicitApproval(name string, req *sdk.ElicitRequest) (*sdk.ElicitResult, error) {
	msg := req.Params.Message
	if msg == "" {
		// URL-mode elicitation (a nonce link to open) carries no message, and
		// there is no form to render. Never prompt on blank text: report it as
		// unanswerable so the server fails closed.
		return nil, fmt.Errorf("elicitation has no message")
	}
	approved, err := wire.RequestApproval(msg, "mcp:"+name, "MCP elicitation")
	if err != nil {
		return nil, err
	}
	if approved {
		return &sdk.ElicitResult{Action: "accept"}, nil
	}
	return &sdk.ElicitResult{Action: "decline"}, nil
}

// selectTransport resolves the transport name, inferring it when empty.
func selectTransport(cfg ServerConfig) (string, error) {
	t := strings.ToLower(strings.TrimSpace(cfg.Transport))
	if t == "" {
		switch {
		case cfg.Command != "":
			return "stdio", nil
		case cfg.URL != "":
			return "http", nil
		default:
			return "", fmt.Errorf("no command or url configured")
		}
	}
	switch t {
	case "stdio":
		return "stdio", nil
	case "http", "streamable-http", "streamable":
		return "http", nil
	default:
		return "", fmt.Errorf("unsupported transport %q", cfg.Transport)
	}
}

// buildEnv assembles the minimal child environment: PATH and HOME from Yap's
// own process, plus the configured variables resolved from their sources.
func buildEnv(extra map[string]string) ([]string, error) {
	env := []string{"PATH=" + os.Getenv("PATH")}
	if h := os.Getenv("HOME"); h != "" {
		env = append(env, "HOME="+h)
	}
	for dest, src := range extra {
		if dest == "" || strings.ContainsAny(dest, "\x00=") {
			return nil, fmt.Errorf("invalid env var name %q", dest)
		}
		v := os.Getenv(src)
		if v == "" {
			return nil, fmt.Errorf("env var %q (for %q) is not set", src, dest)
		}
		env = append(env, dest+"="+v)
	}
	return env, nil
}

// buildServerEnv scopes the temp override to a session-owned subprocess.
func buildServerEnv(cfg ServerConfig) ([]string, error) {
	env, err := buildEnv(cfg.Env)
	if err != nil {
		return nil, err
	}
	// An explicit user TMPDIR mapping takes precedence. No os.Setenv: HTTP
	// clients and other subprocesses must not inherit this server's directory.
	if cfg.tmpDir != "" {
		if _, configured := cfg.Env["TMPDIR"]; !configured {
			env = append(env, "TMPDIR="+cfg.tmpDir)
		}
	}
	return env, nil
}

// resolveHeader turns a header spec into its literal value. A spec is an
// environment-variable name, optionally prefixed by a literal scheme and a
// single space (e.g. "Bearer CENSYS_API_KEY"); the prefix is sent verbatim, so
// a server that needs "Authorization: Bearer <token>" can be expressed
// without embedding the token in settings.json.
func resolveHeader(spec string) (string, error) {
	src := spec
	var prefix string
	if i := strings.IndexByte(spec, ' '); i >= 0 {
		prefix, src = spec[:i+1], spec[i+1:]
	}
	v := os.Getenv(src)
	if v == "" {
		return "", fmt.Errorf("env var %q is not set", src)
	}
	return prefix + v, nil
}

// headerClient binds configured headers and redirects to the endpoint's origin.
func headerClient(endpoint string, headers map[string]string) (*http.Client, error) {
	origin, err := url.Parse(endpoint)
	if err != nil || origin.Hostname() == "" || (origin.Scheme != "http" && origin.Scheme != "https") {
		return nil, fmt.Errorf("invalid MCP HTTP endpoint")
	}
	return &http.Client{
		Transport: headerRoundTripper{base: http.DefaultTransport, headers: headers, origin: origin},
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if !sameOrigin(origin, req.URL) {
				return fmt.Errorf("MCP cross-origin redirect rejected")
			}
			if len(via) >= 10 {
				return fmt.Errorf("stopped after 10 redirects")
			}
			return nil
		},
	}, nil
}

func sameOrigin(a, b *url.URL) bool {
	return strings.EqualFold(a.Scheme, b.Scheme) &&
		strings.EqualFold(a.Hostname(), b.Hostname()) && effectivePort(a) == effectivePort(b)
}

func effectivePort(u *url.URL) string {
	if port := u.Port(); port != "" {
		return port
	}
	if strings.EqualFold(u.Scheme, "https") {
		return "443"
	}
	return "80"
}

type headerRoundTripper struct {
	base    http.RoundTripper
	headers map[string]string
	origin  *url.URL
}

func (rt headerRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	if !sameOrigin(rt.origin, req.URL) {
		return nil, fmt.Errorf("MCP cross-origin request rejected")
	}
	r2 := req.Clone(req.Context())
	for k, v := range rt.headers {
		r2.Header.Set(k, v)
	}
	return rt.base.RoundTrip(r2)
}

type client struct {
	session *sdk.ClientSession
	cmd     *exec.Cmd // stdio subprocess; nil for http
}

func (c *client) listTools(ctx context.Context) ([]Tool, error) {
	res, err := c.session.ListTools(ctx, nil)
	if err != nil {
		return nil, err
	}
	out := make([]Tool, 0, len(res.Tools))
	for _, t := range res.Tools {
		schema, err := json.Marshal(t.InputSchema)
		if err != nil {
			schema = nil
		}
		out = append(out, Tool{Name: t.Name, Description: t.Description, InputSchema: schema})
	}
	return out, nil
}

func (c *client) callTool(ctx context.Context, name string, args json.RawMessage) (Result, error) {
	var a map[string]any
	if len(args) > 0 {
		if err := json.Unmarshal(args, &a); err != nil {
			return Result{}, fmt.Errorf("mcp %s: invalid arguments: %w", name, err)
		}
	}
	res, err := c.session.CallTool(ctx, &sdk.CallToolParams{Name: name, Arguments: a})
	if err != nil {
		return Result{}, err
	}
	return toResult(res), nil
}

func (c *client) close() error {
	err := c.session.Close()
	// The stdio transport closes stdin and kills the direct child, but not
	// its process group; sweep any stragglers it left behind.
	if c.cmd != nil && c.cmd.Process != nil {
		_ = syscall.Kill(-c.cmd.Process.Pid, syscall.SIGKILL)
	}
	return err
}

func toResult(res *sdk.CallToolResult) Result {
	r := Result{IsError: res.IsError}
	for _, c := range res.Content {
		if b, err := json.Marshal(c); err == nil {
			r.Content = append(r.Content, b)
		}
	}
	if res.StructuredContent != nil {
		if b, err := json.Marshal(res.StructuredContent); err == nil {
			r.StructuredContent = b
		}
	}
	return r
}
