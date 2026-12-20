package safety

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"boers.email/yap/agent/utils"
)

// FilterEnvironment returns a non-nil copy of env without recognized credential
// variables. env uses os.Environ's NAME=value format. It does not change the
// parent environment. Unreadable settings leave only the built-in name filter.
func FilterEnvironment(env []string) []string {
	return filterEnvironment(env, configuredCredentialNames())
}

// Match whole names or underscore/hyphen-delimited suffixes, not arbitrary
// substrings such as TOKENIZERS_PARALLELISM or PASSWORD_STORE_DIR.
var credentialEnvName = regexp.MustCompile(`(?i)(^|[_-])(?:api[_-]?key|secret[_-]?(?:access[_-]?)?key|access[_-]?key(?:[_-]?id)?|private[_-]?key|client[_-]?secret|api[_-]?secret|access[_-]?token|auth[_-]?token|refresh[_-]?token|id[_-]?token|token|password|passwd|secret|authorization|credentials)$`)

func secretEnvironmentName(name string) bool {
	if credentialEnvName.MatchString(name) {
		return true
	}
	switch strings.ToUpper(name) {
	case "AWS_SECURITY_TOKEN", "GOOGLE_APPLICATION_CREDENTIALS", "AZURE_CLIENT_CERTIFICATE_PASSWORD",
		"DOCKER_AUTH_CONFIG":
		return true
	}
	return false
}

var nixCredentialSetting = regexp.MustCompile(`(?m)^\s*(?:extra-)?(?:access-tokens|secret-key-files)\s*=`)

func filterEnvironment(env []string, configured map[string]bool) []string {
	out := make([]string, 0, len(env))
	for _, entry := range env {
		name, value, ok := strings.Cut(entry, "=")
		if !ok || name == "" {
			continue
		}
		if configured[name] || secretEnvironmentName(name) ||
			(name == "NIX_CONFIG" && nixCredentialSetting.MatchString(value)) {
			continue
		}
		out = append(out, entry)
	}
	return out
}

// Decode only the credential references; do not resolve values or load providers
// (which would pull the MCP/tool dependency graph into safety).
func configuredCredentialNames() map[string]bool {
	var cfg struct {
		Providers map[string]struct {
			APIKeyEnv string `json:"api_key_env"`
		} `json:"providers"`
		MCP map[string]struct {
			Headers map[string]string `json:"headers"`
			Env     map[string]string `json:"env"`
		} `json:"mcp"`
	}
	data, err := os.ReadFile(filepath.Join(utils.ConfigDir(), "settings.json"))
	if err != nil || json.Unmarshal(data, &cfg) != nil {
		return nil
	}
	names := make(map[string]bool)
	for _, provider := range cfg.Providers {
		if provider.APIKeyEnv != "" {
			names[provider.APIKeyEnv] = true
		}
	}
	for _, server := range cfg.MCP {
		for _, spec := range server.Headers {
			// Same single-space scheme syntax as mcp.resolveHeader.
			if i := strings.IndexByte(spec, ' '); i >= 0 {
				spec = spec[i+1:]
			}
			if spec != "" {
				names[spec] = true
			}
		}
		for dest, src := range server.Env {
			if src != "" && secretEnvironmentName(dest) {
				names[src] = true
			}
		}
	}
	return names
}
