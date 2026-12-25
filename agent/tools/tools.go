// Package tools holds the agent's callable tools. Every non-test Go file in
// this directory except tools.go (the registry below) defines exactly one
// tool, self-registering via Register in init(); MCP tools register at runtime
// through RegisterRaw (R-compiled-tools, R-mcp).
//
// A tool defines an Args struct; the provider-facing JSON schema is reflected
// from it (invopop/jsonschema) and incoming arguments are validated against the
// compiled schema (santhosh-tekuri/jsonschema) before run is called.
//
// Each tool may declare static guard rules with Gate in its init(); every
// registered rule is surfaced by `yap guard` and the guard board.
package tools

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"sort"
	"strings"
	"sync"

	"github.com/invopop/jsonschema"
	schema "github.com/santhosh-tekuri/jsonschema/v6"

	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/wire"
)

// Tool is a single callable tool. result is sent back to the model; ui is
// an optional display-only payload for the buffer (yap:ui, R-tool-region).
type Tool struct {
	Name        string
	Description string
	Schema      json.RawMessage // generated from the tool's Args struct
	Namespace   string          // optional originating server
	ScriptType  string          // optional TypeScript return type for Code Mode
	LocalName   string          // name within the namespace
	run         func(args json.RawMessage) (result, ui string, err error)
	runScript   ScriptRunner
	runOutcome  func(json.RawMessage) (string, string, *wire.ToolOutcome, error)
}

var registryMu sync.RWMutex

var registry = map[string]*Tool{}

var networkGuard *safety.NetworkGuard

// SetNetworkGuard installs the immutable destination policy for the turn.
func SetNetworkGuard(g *safety.NetworkGuard) {
	registryMu.Lock()
	networkGuard = g
	registryMu.Unlock()
}

// Run executes the tool's validated run function.
func (t *Tool) Run(args json.RawMessage) (result, ui string, err error) {
	return t.run(args)
}

// RunOutcome executes a tool with optional display-only execution metadata.
func (t *Tool) RunOutcome(args json.RawMessage) (string, string, *wire.ToolOutcome, error) {
	if t.runOutcome != nil {
		return t.runOutcome(args)
	}
	result, ui, err := t.Run(args)
	return result, ui, nil, err
}

// ScriptRunner returns the normal audit text and an optional JSON script value.
type ScriptRunner func(context.Context, json.RawMessage) (string, json.RawMessage, error)

// RunScript uses the script-specific result when available, otherwise text.
func (t *Tool) RunScript(ctx context.Context, args json.RawMessage) (string, json.RawMessage, error) {
	if t.runScript != nil {
		return t.runScript(ctx, args)
	}
	text, _, _, err := t.RunOutcome(args)
	return text, nil, err
}

// Register adds a tool; called from each tool file's init(). T is the
// tool's argument struct: json tags name the parameters (omitempty =
// optional), jsonschema tags carry descriptions.
func Register[T any](name, description string, run func(args *T) (result, ui string, err error), outcomeRun ...func(*T, **wire.ToolOutcome) (string, string, error)) {
	RegisterWithScript(name, description, run, "", nil, outcomeRun...)
}

// RegisterWithScript adds a typed tool with an optional structured Code Mode result.
func RegisterWithScript[T any](name, description string, run func(*T) (string, string, error), scriptType string, script func(context.Context, *T) (string, json.RawMessage, error), outcomeRun ...func(*T, **wire.ToolOutcome) (string, string, error)) {
	// Inline every nested struct; do not emit $defs/$ref. Moonshot's
	// schema validator rejects $ref to $defs as "infinite recursion
	// without termination condition".
	r := &jsonschema.Reflector{ExpandedStruct: true, DoNotReference: true}
	s := r.Reflect(new(T))
	s.Version = "" // omit $schema; providers do not need it
	schemaJSON, err := json.Marshal(s)
	if err != nil {
		panic(fmt.Sprintf("tools: %s: reflect schema: %v", name, err))
	}
	validate, err := compileSchema(schemaJSON)
	if err != nil {
		panic(fmt.Sprintf("tools: %s: %v", name, err))
	}
	parse := func(raw json.RawMessage) (*T, error) {
		if err := validate(raw); err != nil {
			return nil, err
		}
		var args T
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, fmt.Errorf("invalid arguments: %v", err)
		}
		return &args, nil
	}
	validated := func(raw json.RawMessage) (string, string, error) {
		args, err := parse(raw)
		if err != nil {
			return "", "", err
		}
		return run(args)
	}
	var runOutcome func(json.RawMessage) (string, string, *wire.ToolOutcome, error)
	if len(outcomeRun) > 0 {
		runOutcome = func(raw json.RawMessage) (string, string, *wire.ToolOutcome, error) {
			args, err := parse(raw)
			if err != nil {
				return "", "", nil, err
			}
			var outcome *wire.ToolOutcome
			result, ui, err := outcomeRun[0](args, &outcome)
			return result, ui, outcome, err
		}
	}
	var runScript ScriptRunner
	if script != nil {
		runScript = func(ctx context.Context, raw json.RawMessage) (string, json.RawMessage, error) {
			args, err := parse(raw)
			if err != nil {
				return "", nil, err
			}
			return script(ctx, args)
		}
	}
	registryMu.Lock()
	defer registryMu.Unlock()
	registry[name] = &Tool{
		Name:        name,
		Description: description,
		Schema:      schemaJSON,
		ScriptType:  scriptType,
		runScript:   runScript,
		run:         validated,
		runOutcome:  runOutcome,
	}
}

// compileSchema compiles a JSON schema and returns a validator over raw
// arguments. The validator returns a model-readable error when the arguments
// are not valid JSON or fail validation.
func compileSchema(schemaJSON json.RawMessage) (func(json.RawMessage) error, error) {
	doc, err := schema.UnmarshalJSON(bytes.NewReader(schemaJSON))
	if err != nil {
		return nil, err
	}
	c := schema.NewCompiler()
	if err := c.AddResource("schema.json", doc); err != nil {
		return nil, err
	}
	compiled, err := c.Compile("schema.json")
	if err != nil {
		return nil, err
	}
	return func(raw json.RawMessage) error {
		var v any
		if err := json.Unmarshal(raw, &v); err != nil {
			return fmt.Errorf("invalid arguments: %v", err)
		}
		if err := compiled.Validate(v); err != nil {
			// The model sees this and can correct its call.
			return fmt.Errorf("invalid arguments: %v", err)
		}
		return nil
	}, nil
}

// RegisterRaw registers a tool whose schema is supplied directly instead of
// reflected from a Go struct. The MCP integration uses it: schemas come from
// external servers at runtime. It returns an error instead of panicking so a
// malformed server schema cannot crash the backend.
func RegisterRaw(name, description string, schemaJSON json.RawMessage, run func(json.RawMessage) (string, string, error)) error {
	return RegisterNamespacedRaw(name, description, schemaJSON, "", "", run)
}

// RegisterNamespacedRaw is RegisterRaw with script discovery metadata. The
// registry key, permissions and direct tool declarations still use name.
func RegisterNamespacedRaw(name, description string, schemaJSON json.RawMessage, namespace, localName string, run func(json.RawMessage) (string, string, error)) error {
	return RegisterScriptRaw(name, description, schemaJSON, namespace, localName, run, "", nil)
}

// RegisterScriptRaw registers a raw tool with a separate, validated script runner.
func RegisterScriptRaw(name, description string, schemaJSON json.RawMessage, namespace, localName string, run func(json.RawMessage) (string, string, error), scriptType string, script ScriptRunner) error {
	registryMu.Lock()
	defer registryMu.Unlock()
	if _, exists := registry[name]; exists {
		return fmt.Errorf("tools: %s is already registered", name)
	}
	validate, err := compileSchema(schemaJSON)
	if err != nil {
		return fmt.Errorf("tools: %s: %v", name, err)
	}
	validated := func(raw json.RawMessage) (string, string, error) {
		if err := validate(raw); err != nil {
			return "", "", err
		}
		return run(raw)
	}
	t := &Tool{Name: name, Description: description, Schema: schemaJSON, Namespace: namespace, LocalName: localName, ScriptType: scriptType, run: validated}
	if script != nil {
		t.runScript = func(ctx context.Context, raw json.RawMessage) (string, json.RawMessage, error) {
			if err := validate(raw); err != nil {
				return "", nil, err
			}
			return script(ctx, raw)
		}
	}
	registry[name] = t
	return nil
}

// UnregisterPrefix removes every registered tool whose name starts with
// prefix. The MCP integration calls it before re-registering the turn's
// discovered tools, so tools from a server that went away do not linger.
func UnregisterPrefix(prefix string) {
	registryMu.Lock()
	defer registryMu.Unlock()
	for name := range registry {
		if strings.HasPrefix(name, prefix) {
			delete(registry, name)
		}
	}
}

// Get returns a tool by name.
func Get(name string) (*Tool, bool) {
	registryMu.RLock()
	defer registryMu.RUnlock()
	t, ok := registry[name]
	return t, ok
}

// GuardRule is one registered guard rule, as surfaced to `yap guard` and the
// frontend's guard board.
type GuardRule struct {
	Tool string `json:"tool"`
	Name string `json:"name"`
}

// guardGate is a tool's static rule set: one inspect function that extracts
// the text the rules match on from the tool's arguments, plus the ordered
// rules themselves.
type guardGate struct {
	tool    string
	inspect func(args json.RawMessage) string
	rules   []safety.Rule
}

var guards []guardGate

// Gate registers static approval rules for a tool, called from the tool's
// init() after Register. `inspect` extracts the text the rules match on from
// the tool's typed arguments; a rule with a safety.Shell predicate instead
// parses that text as a shell command line (see safety/shell.go). Rules are
// matched in order and the first match pauses the call for approval. Rules
// live in the tool's source file, so the guard board and `yap guard` pick them
// up automatically.
func Gate[T any](name string, inspect func(*T) string, rules ...safety.Rule) {
	guards = append(guards, guardGate{
		tool:  name,
		rules: rules,
		inspect: func(raw json.RawMessage) string {
			var a T
			if json.Unmarshal(raw, &a) != nil {
				return ""
			}
			return inspect(&a)
		},
	})
}

// Rules returns every registered guard rule sorted by (tool, name), for the
// `yap guard` listing and the frontend guard board.
func Rules() []GuardRule {
	var out []GuardRule
	for _, g := range guards {
		for _, r := range g.rules {
			out = append(out, GuardRule{Tool: g.tool, Name: r.Name})
		}
	}
	for _, tool := range []string{"bash", "fetch", "mcp_*"} {
		out = append(out, GuardRule{Tool: tool, Name: "mentions protected destination (configured guard.network)"})
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Tool != out[j].Tool {
			return out[i].Tool < out[j].Tool
		}
		return out[i].Name < out[j].Name
	})
	return out
}

// Match returns the name of the first guard rule for tool `name` that trips
// on args, or "" when none do.
func Match(name string, args json.RawMessage) string {
	for _, g := range guards {
		if g.tool != name {
			continue
		}
		if reason := safety.MatchRules(g.rules, g.inspect(args)); reason != "" {
			return reason
		}
	}
	return matchNetworkMention(name, args)
}

func matchNetworkMention(name string, args json.RawMessage) string {
	registryMu.RLock()
	g := networkGuard
	registryMu.RUnlock()
	if g == nil {
		return ""
	}
	if name == "bash" || name == "fetch" {
		var a struct {
			Command string `json:"command"`
			URL     string `json:"url"`
		}
		if json.Unmarshal(args, &a) != nil {
			return ""
		}
		if name == "bash" {
			return g.Match(a.Command)
		}
		u, err := url.Parse(a.URL)
		if err != nil {
			return ""
		}
		return g.Match(u.Hostname())
	}
	if !strings.HasPrefix(name, "mcp_") {
		return ""
	}
	var value any
	if json.Unmarshal(args, &value) != nil {
		return ""
	}
	var visit func(any) string
	visit = func(v any) string {
		switch v := v.(type) {
		case string:
			return g.Match(v)
		case []any:
			for _, child := range v {
				if reason := visit(child); reason != "" {
					return reason
				}
			}
		case map[string]any:
			keys := make([]string, 0, len(v))
			for key := range v {
				keys = append(keys, key)
			}
			sort.Strings(keys)
			for _, key := range keys {
				if reason := visit(v[key]); reason != "" {
					return reason
				}
			}
		}
		return ""
	}
	return visit(value)
}

// All returns all registered tools, sorted by name (stable requests).
func All() []*Tool {
	registryMu.RLock()
	defer registryMu.RUnlock()
	names := make([]string, 0, len(registry))
	for n := range registry {
		names = append(names, n)
	}
	sort.Strings(names)
	out := make([]*Tool, 0, len(names))
	for _, n := range names {
		out = append(out, registry[n])
	}
	return out
}
