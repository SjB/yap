package mcp

import "encoding/json"

// ServerConfig is one MCP server from user-controlled settings.json. Env and
// Headers map destination names to environment-variable names, never
// credential values.
type ServerConfig struct {
	// Transport selects the connection: "stdio" or "http" (Streamable HTTP).
	// Empty infers from which of Command/URL is set.
	Transport string `json:"transport,omitempty"`

	// stdio: a local server launched as a subprocess.
	Command string   `json:"command,omitempty"`
	Args    []string `json:"args,omitempty"`
	Cwd     string   `json:"cwd,omitempty"`
	// Env maps a variable name for the child to an environment-variable name
	// in Yap's own environment. The child gets a minimal environment (PATH,
	// HOME) plus these resolved variables; Yap's full environment is never
	// inherited.
	Env map[string]string `json:"env,omitempty"`

	// http: a remote Streamable HTTP endpoint.
	URL string `json:"url,omitempty"`
	// Headers maps an HTTP header name to an environment-variable name whose
	// value is sent with every request (e.g. "x-api-key" -> "EXA_API_KEY").
	// A value may carry a literal scheme prefix separated by a single space
	// (e.g. "Bearer CENSYS_API_KEY" sends "Authorization: Bearer <value>").
	Headers map[string]string `json:"headers,omitempty"`

	// Tools selects which of the server's tools to expose. nil (omitted)
	// exposes all; an explicit empty list exposes none.
	Tools []string `json:"tools,omitempty"`

	// Lazy marks a situational server (a debugger, reverse-engineering tool,
	// ...). The server is still connected and its tools discovered at turn
	// start; the turn loop activates it eagerly (see syncMCPTools) so the tool
	// set stays stable across a turn and the provider's cached prompt prefix
	// survives. A mid-turn activation would grow the tool set and invalidate
	// that cache, which costs far more on a subscription plan than the context
	// the definitions occupy. The flag is retained so existing settings keep
	// working, but it no longer defers tool exposure.
	Lazy bool `json:"lazy,omitempty"`
}

// Tool is a discovered MCP tool, as exposed to the provider.
type Tool struct {
	Name        string
	Description string
	InputSchema json.RawMessage
	// Server is the originating server name (set for every MCP tool).
	Server string
	// Loader marks a lazy server's single loader tool: calling it activates
	// the server's real tools rather than running a server tool.
	Loader bool
}

// Result is one tool call's raw outcome. Content holds the server's content
// blocks as raw JSON; StructuredContent is set when the server returned
// structured output.
type Result struct {
	Content           []json.RawMessage
	StructuredContent json.RawMessage
	IsError           bool
}
