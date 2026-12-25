package mcp

import (
	"context"
	"encoding/json"
	"fmt"
	"hash/fnv"
	"maps"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"boers.email/yap/agent/utils"
)

const (
	// maxToolNameRunes is the provider limit on a public tool name.
	maxToolNameRunes = 64
	// maxServerRunes caps the server part of a public name so a long server
	// name cannot crowd out the tool name it prefixes.
	maxServerRunes = 24
	// nameHashLen is the length of the suffix that keeps two truncated names
	// distinct: an underscore plus 8 hex digits.
	nameHashLen = 9

	// maxLoaderDescription caps the summary a lazy server puts in context on
	// every turn. Without it a server with hundreds of tools could cost more
	// there than the eager definitions lazy mode replaces.
	maxLoaderDescription = 4000
)

// syncTimeout bounds connect + tools/list for one server. Sync runs with the
// manager lock held, so a server that never answers would otherwise stall the
// turn (and every tool call behind the lock). A timed-out server is retried
// next turn, since nothing is cached for it. A var so tests can shorten it.
var syncTimeout = 60 * time.Second

// Manager keeps one connected client per configured server for the lifetime
// of the backend. Tools are discovered once per connection and cached; a
// reconnect (config change) re-lists them. The call path releases the lock
// before talking to a server, so a slow tool never blocks Sync.
type Manager struct {
	dial    func(context.Context, string, ServerConfig) (serverClient, error)
	mu      sync.Mutex
	servers map[string]*server
	owners  map[string]owner
}

type owner struct {
	server string
	loader bool
}

type server struct {
	active bool
	name   string
	cfg    ServerConfig
	client serverClient
	pub    map[string]toolInfo // public name -> discovered tool
	order  []string            // sorted public names
	// warnings holds load-time problems (a dropped tool, ...) for the next
	// Sync to report. An error that costs one tool must not cost the server.
	warnings []string
}

type toolInfo struct {
	original string
	desc     string
	schema   json.RawMessage
}

// NewManager returns a Manager that connects to servers through the official
// Go SDK.
func NewManager() *Manager {
	return &Manager{dial: dialServer, servers: map[string]*server{}}
}

// Sync reconciles the manager with cfg and returns the currently available
// tools plus one error per unavailable server (or per tool a server had to
// drop). Tools are still returned when some servers fail, so an optional
// server never blocks the turn. Servers whose config is unchanged keep their
// cached tool list; only a newly connected (or reconnected) server lists
// tools.
func (m *Manager) Sync(ctx context.Context, cfg map[string]ServerConfig) ([]Tool, []error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	// Close servers no longer configured.
	for name, s := range m.servers {
		if _, ok := cfg[name]; !ok {
			_ = s.client.close()
			delete(m.servers, name)
		}
	}

	var errs []error
	names := make([]string, 0, len(cfg))
	for name := range cfg {
		names = append(names, name)
	}
	sort.Strings(names)

	// One pass in sorted server order: connect (which discovers the tools),
	// reserve every public name in that same order — loader first, then the
	// server's tools — and emit as we go. Every lookup uses this one ownership
	// table, so a collision can never route to a different server at call time.
	// Each server's own names are settled by the time it is emitted: a later
	// collision loses to the name already reserved here.
	var tools []Tool
	m.owners = map[string]owner{}
	reserve := func(pub, name string, loader bool) bool {
		if prev, ok := m.owners[pub]; ok {
			errs = append(errs, fmt.Errorf("mcp name %q from %q collides with %q", pub, name, prev.server))
			return false
		}
		m.owners[pub] = owner{server: name, loader: loader}
		return true
	}
	for _, name := range names {
		runtimeCfg, err := sessionConfig(name, cfg[name], utils.CacheBase())
		if err != nil {
			errs = append(errs, fmt.Errorf("mcp server %q: %w", name, err))
			continue
		}
		s, err := m.ensureLocked(ctx, name, runtimeCfg)
		if err != nil {
			errs = append(errs, fmt.Errorf("mcp server %q: %w", name, err))
			continue
		}
		for _, w := range s.warnings {
			errs = append(errs, fmt.Errorf("mcp server %q: %s", name, w))
		}
		s.warnings = nil
		loader := s.cfg.Lazy && len(s.order) > 0 && reserve(loaderName(name), name, true)
		for _, pub := range s.order {
			reserve(pub, name, false)
		}
		owned := m.toolsLocked(name)
		if loader {
			// Keep the loader callable after activation: explicit loading is idempotent.
			tools = append(tools, loaderTool(name, owned))
		}
		if s.cfg.Lazy && !s.active {
			continue
		}
		tools = append(tools, owned...)
	}
	return tools, errs
}

// ensureLocked returns the client for name, reusing it when the config is
// unchanged and reconnecting when it changed.
func (m *Manager) ensureLocked(ctx context.Context, name string, cfg ServerConfig) (*server, error) {
	if s, ok := m.servers[name]; ok && configEqual(s.cfg, cfg) {
		return s, nil
	}
	if s, ok := m.servers[name]; ok {
		_ = s.client.close()
		delete(m.servers, name)
	}
	ctx, cancel := context.WithTimeout(ctx, syncTimeout)
	defer cancel()
	cl, err := m.dial(ctx, name, cfg)
	if err != nil {
		return nil, err
	}
	s := &server{name: name, cfg: cfg, client: cl, pub: map[string]toolInfo{}}
	if err := s.load(ctx); err != nil {
		_ = cl.close()
		return nil, err
	}
	m.servers[name] = s
	return s, nil
}

// load lists the server's tools once and builds the public-name mapping,
// honoring the configured allowlist. It runs only on connect/reconnect: the
// list is cached for the connection's lifetime. tools/list_changed
// notifications would let us refresh in place, but they are only negotiated
// at protocol 2026-07-28+ (which Yap pins away from to skip the SDK's
// server/discover probe), so a server's tools are re-read on reconnect only.
func (s *server) load(ctx context.Context) error {
	list, err := s.client.listTools(ctx)
	if err != nil {
		return err
	}
	allow := map[string]bool{}
	if s.cfg.Tools != nil {
		for _, t := range s.cfg.Tools {
			allow[t] = true
		}
	}
	pub := map[string]toolInfo{}
	var order, warnings []string
	for _, t := range list {
		if s.cfg.Tools != nil && !allow[t.Name] {
			continue
		}
		p := publicName(s.name, t.Name)
		if prev, ok := pub[p]; ok {
			// Keep the first tool and drop the rest: one collision must not
			// take the whole server down with it (it once did).
			warnings = append(warnings, fmt.Sprintf("tools %q and %q both map to %q; exposing %q", prev.original, t.Name, p, prev.original))
			continue
		}
		desc := t.Description
		if s.cfg.outputDir != "" {
			desc += outputGuidance(s.cfg.outputDir)
		}
		pub[p] = toolInfo{original: t.Name, desc: desc, schema: t.InputSchema}
		order = append(order, p)
	}
	sort.Strings(order)
	s.pub = pub
	s.order = order
	s.warnings = warnings
	return nil
}

// toolsLocked returns only tools this server owns, never collision losers.
func (m *Manager) toolsLocked(name string) []Tool {
	s := m.servers[name]
	var out []Tool
	for _, pub := range s.order {
		if o, ok := m.owners[pub]; !ok || o.server != name || o.loader {
			continue
		}
		info := s.pub[pub]
		out = append(out, Tool{Name: pub, Description: info.desc, InputSchema: info.schema, Server: name, LocalName: info.original})
	}
	return out
}

// PendingTools returns cached definitions for inactive lazy servers, without
// activating them. Only the winning owner of each public tool is included.
func (m *Manager) PendingTools() []Tool {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []Tool
	for _, name := range slices.Sorted(maps.Keys(m.servers)) {
		s := m.servers[name]
		if s.cfg.Lazy && !s.active {
			out = append(out, m.toolsLocked(name)...)
		}
	}
	return out
}

// Activate exposes a lazy server's definitions for this connection's lifetime.
// Registration still validates schemas; callers must report registration errors.
// Repeated activation returns the same definitions.
func (m *Manager) Activate(name string) ([]Tool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	s, ok := m.servers[name]
	if !ok {
		return nil, fmt.Errorf("unknown MCP server %q", name)
	}
	if !s.cfg.Lazy {
		return nil, fmt.Errorf("MCP server %q is not lazy", name)
	}
	s.active = true
	return m.toolsLocked(name), nil
}

// LazyServerFor resolves a discovered lazy tool by actual ownership, not by
// guessing a server prefix. Unknown names and loader names never activate.
func (m *Manager) LazyServerFor(publicName string) (string, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	o, ok := m.owners[publicName]
	if !ok || o.loader {
		return "", false
	}
	s := m.servers[o.server]
	if s == nil || !s.cfg.Lazy {
		return "", false
	}
	return o.server, true
}

// Call invokes the tool behind publicName with args, returning the normalized
// result text.
func (m *Manager) Call(ctx context.Context, publicName string, args json.RawMessage) (string, error) {
	res, err := m.CallResult(ctx, publicName, args)
	if err != nil {
		return "", err
	}
	return res.Text(), nil
}

// CallResult invokes a tool and returns its protocol result before text normalization.
func (m *Manager) CallResult(ctx context.Context, publicName string, args json.RawMessage) (Result, error) {
	m.mu.Lock()
	var cl serverClient
	var original string
	if o, ok := m.owners[publicName]; ok && !o.loader {
		if s := m.servers[o.server]; s != nil {
			cl, original = s.client, s.pub[publicName].original
		}
	}
	m.mu.Unlock()
	if cl == nil {
		return Result{}, fmt.Errorf("unknown MCP tool %q", publicName)
	}
	return cl.callTool(ctx, original, args)
}

// Close disconnects every server.
func (m *Manager) Close() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.owners = nil
	for name, s := range m.servers {
		_ = s.client.close()
		delete(m.servers, name)
	}
}

// loaderName is the public name of a lazy server's loader tool.
func loaderName(serverName string) string {
	return "mcp_" + sanitize(serverName, maxServerRunes)
}

// publicName namespaces a server's tool as mcp_<server>_<tool>, spending the
// provider's name budget on the tool name rather than a fixed slice of it.
func publicName(serverName, tool string) string {
	prefix := loaderName(serverName) + "_"
	return prefix + sanitize(tool, maxToolNameRunes-len(prefix))
}

// loaderTool builds the single tool a lazy server exposes before activation.
// Its description summarizes what the server offers (names + clipped one-line
// descriptions) so the model can decide whether to pull the real definitions
// in; schemas are cached on connection but only exposed after activation.
// The names it lists are the public ones, because those are what the model
// can actually call; a truncated public name would be unusable to it.
func loaderTool(name string, tools []Tool) Tool {
	var b strings.Builder
	b.WriteString("Load the tools of the ")
	b.WriteString(name)
	b.WriteString(" MCP server into context. Calling a listed tool directly by name also loads them. Tools:")
	listed := 0
	for _, t := range tools {
		entry := " " + t.Name + " — " + clip(t.Description, 60) + ";"
		if b.Len()+len(entry) > maxLoaderDescription {
			break
		}
		b.WriteString(entry)
		listed++
	}
	if rest := len(tools) - listed; rest > 0 {
		fmt.Fprintf(&b, " and %d more not listed here.", rest)
	}
	return Tool{
		Name:        loaderName(name),
		Description: b.String(),
		InputSchema: json.RawMessage(`{"type":"object"}`),
		Server:      name,
		Loader:      true,
	}
}

// clip collapses whitespace and truncates s to at most n runes, never
// splitting a multi-byte character: half a rune makes a provider reject the
// request, and makes Neovim read the transcript back as latin1.
func clip(s string, n int) string {
	return utils.CapRunes(strings.Join(strings.Fields(s), " "), n, "…")
}

// sanitize maps a name onto the conservative set model providers accept
// (letters, digits, underscore, hyphen) and truncates it to at most max
// runes. Truncation keeps a short hash of the full name so two distinct long
// names that share a prefix (e.g. list_available_data_definition_groups vs
// ..._definitions) do not collapse onto the same public name. Non-ASCII runs
// become '_', so the result is pure ASCII and runes equal bytes.
func sanitize(s string, max int) string {
	var b strings.Builder
	for _, r := range s {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '_', r == '-':
			b.WriteRune(r)
		default:
			b.WriteByte('_')
		}
	}
	out := b.String()
	if out == "" {
		out = "tool"
	}
	if len(out) <= max {
		return out
	}
	if max <= nameHashLen {
		return out[:max]
	}
	h := fnv.New32a()
	_, _ = h.Write([]byte(out))
	return out[:max-nameHashLen] + "_" + fmt.Sprintf("%08x", h.Sum32())
}

func configEqual(a, b ServerConfig) bool {
	return a.tmpDir == b.tmpDir &&
		a.outputDir == b.outputDir &&
		a.Lazy == b.Lazy &&
		a.Transport == b.Transport &&
		a.Command == b.Command &&
		strings.Join(a.Args, "\x00") == strings.Join(b.Args, "\x00") &&
		a.Cwd == b.Cwd &&
		a.URL == b.URL &&
		maps.Equal(a.Env, b.Env) &&
		maps.Equal(a.Headers, b.Headers) &&
		equalStringSlice(a.Tools, b.Tools)
}

func equalStringSlice(a, b []string) bool {
	// nil (expose all) and empty (expose none) are distinct for a Tools
	// allowlist, so they must not compare equal; slices.Equal treats them as
	// equal and cannot be used alone here.
	if (a == nil) != (b == nil) {
		return false
	}
	return slices.Equal(a, b)
}
