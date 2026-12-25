package codemode

import (
	_ "embed"
	"encoding/json"
	"regexp"
	"slices"
	"strings"

	"github.com/dop251/goja"

	"boers.email/yap/agent/utils"
)

//go:embed discovery.js
var codemodeDiscoveryJS string

var invalidIdentifier = regexp.MustCompile(`[^a-zA-Z0-9_$]`)

func codemodeIdentifier(name string) string {
	name = invalidIdentifier.ReplaceAllString(name, "_")
	if name == "" || name[0] >= '0' && name[0] <= '9' {
		return "_" + name
	}
	return name
}

// ToolInfo describes a registry key and its script-facing metadata.
type ToolInfo struct {
	Name        string `json:"name"`
	Identifier  string `json:"identifier"`
	Namespace   string `json:"namespace,omitempty"`
	Description string `json:"description"`
	Arguments   string `json:"arguments"`
	Result      string `json:"result"`
}

// Describe derives the script alias and declaration from the registered tool.
func Describe(name, description string, schemaJSON json.RawMessage, namespace, localName, result string) ToolInfo {
	alias := name
	if namespace != "" && localName != "" {
		alias = "mcp__" + namespace + "__" + localName
	}
	var schema any
	_ = json.Unmarshal(schemaJSON, &schema)
	if result == "" {
		result = "string"
	}
	return ToolInfo{name, codemodeIdentifier(alias), namespace, strings.TrimSpace(description), codemodeSchemaType(schema, 0), result}
}

// Render common JSON Schema shapes directly from the schema that validates
// calls. Unhandled or recursive forms are documented as unknown; the host
// still validates the real arguments.
func codemodeSchemaType(raw any, depth int) string {
	if depth >= 6 {
		return "unknown"
	}
	s, _ := raw.(map[string]any)
	if values, ok := s["enum"].([]any); ok && len(values) > 0 {
		var literals []string
		for _, v := range values {
			switch v.(type) {
			case nil, string, bool, float64:
				encoded, _ := json.Marshal(v)
				literals = append(literals, string(encoded))
			default:
				literals = append(literals, "unknown")
			}
		}
		return strings.Join(literals, " | ")
	}
	for _, key := range []string{"anyOf", "oneOf", "allOf"} {
		if variants, ok := s[key].([]any); ok && len(variants) > 0 {
			join := " | "
			if key == "allOf" {
				join = " & "
			}
			var types []string
			for _, v := range variants {
				types = append(types, "("+codemodeSchemaType(v, depth+1)+")")
			}
			return strings.Join(types, join)
		}
	}
	if types, ok := s["type"].([]any); ok {
		var variants []string
		for _, typ := range types {
			variant := make(map[string]any, len(s))
			for key, value := range s {
				variant[key] = value
			}
			variant["type"] = typ
			variants = append(variants, codemodeSchemaType(variant, depth+1))
		}
		return strings.Join(variants, " | ")
	}
	switch s["type"] {
	case "string", "boolean", "number", "null":
		return s["type"].(string)
	case "integer":
		return "number"
	case "array":
		return "Array<" + codemodeSchemaType(s["items"], depth+1) + ">"
	}
	properties, _ := s["properties"].(map[string]any)
	if len(properties) == 0 {
		if s["type"] == "object" {
			return "Record<string, unknown>"
		}
		return "unknown"
	}
	var keys []string
	for key := range properties {
		keys = append(keys, key)
	}
	slices.Sort(keys)
	required, _ := s["required"].([]any)
	var fields []string
	for _, key := range keys {
		name := key
		if name != codemodeIdentifier(name) {
			quoted, _ := json.Marshal(name)
			name = string(quoted)
		}
		if !slices.Contains(required, any(key)) {
			name += "?"
		}
		property, _ := properties[key].(map[string]any)
		if note, ok := property["description"].(string); ok {
			note = utils.Cap(strings.Join(strings.Fields(note), " "), 120)
			name = "/** " + strings.ReplaceAll(note, "*/", "* /") + " */ " + name
		}
		fields = append(fields, name+": "+codemodeSchemaType(properties[key], depth+1))
	}
	return "{ " + strings.Join(fields, "; ") + " }"
}

// Bind installs tools and the discovery globals into a fresh runtime.
func Bind(vm *goja.Runtime, obj *goja.Object, catalog []ToolInfo) error {
	data, err := json.Marshal(catalog)
	if err != nil {
		return err
	}
	initializer, err := vm.RunString(codemodeDiscoveryJS)
	if err != nil {
		return err
	}
	init, _ := goja.AssertFunction(initializer)
	_, err = init(goja.Undefined(), obj, vm.ToValue(string(data)))
	return err
}
