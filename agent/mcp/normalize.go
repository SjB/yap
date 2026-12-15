package mcp

import (
	"encoding/json"
	"fmt"
	"strings"

	"boers.email/yap/agent/utils"
)

// Text converts a raw tool result into the string sent to the model. Text
// blocks are joined; structured content is preferred over text when both
// describe the same payload (many servers return the JSON twice). Unsupported
// content blocks are summarized instead of silently dropped.
func (r Result) Text() string {
	var texts []string
	var unsupported []string
	var links []string
	for _, raw := range r.Content {
		var kind struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(raw, &kind) != nil {
			continue
		}
		switch kind.Type {
		case "text":
			var t struct {
				Text string `json:"text"`
			}
			if json.Unmarshal(raw, &t) == nil && t.Text != "" {
				texts = append(texts, t.Text)
			}
		case "resource":
			// Embedded resources carry the payload nested under "resource";
			// text resources are exactly a file's contents and must reach the
			// model, not be dropped like a blob.
			var r struct {
				Resource struct {
					Text string `json:"text"`
					URI  string `json:"uri"`
				} `json:"resource"`
			}
			if json.Unmarshal(raw, &r) == nil && r.Resource.Text != "" {
				texts = append(texts, r.Resource.Text)
			} else {
				unsupported = append(unsupported, kind.Type)
				if r.Resource.URI != "" {
					links = append(links, resourceGuidance(r.Resource.URI))
				}
			}
		case "resource_link":
			var link struct {
				URI string `json:"uri"`
			}
			if json.Unmarshal(raw, &link) == nil && link.URI != "" {
				// A server-side file URI is not proof of a locally readable file.
				// Preserve the protocol field; do not guess or rewrite prose paths.
				links = append(links, resourceGuidance(link.URI))
			} else {
				unsupported = append(unsupported, kind.Type)
			}
		case "image", "audio":
			unsupported = append(unsupported, kind.Type)
		default:
			unsupported = append(unsupported, kind.Type)
		}
	}

	var out string
	switch {
	case r.IsError:
		switch {
		case len(texts) > 0:
			out = "Error: " + strings.Join(texts, "\n")
		case len(r.StructuredContent) > 0:
			out = "Error: " + string(r.StructuredContent)
		default:
			out = "Error: tool failed"
		}
	case len(r.StructuredContent) > 0:
		out = string(r.StructuredContent)
	default:
		out = strings.Join(texts, "\n")
	}

	if len(links) > 0 {
		out += "\n" + strings.Join(links, "\n")
	}
	if len(unsupported) > 0 {
		out += "\n[unsupported content: " + strings.Join(unsupported, ", ") + "; not imported locally. Ask the server for a file export/download if available, then import it into the session cache or assets directory.]"
	}

	// utils.MaxBytes caps a tool result before it enters context and the audit
	// log, matching the other content-bearing tools.
	return utils.CapNotice(out, utils.MaxBytes, "\n[truncated]")
}

func resourceGuidance(uri string) string {
	return fmt.Sprintf("[MCP resource URI: %q. This is a server resource, not a verified local path. Use the server's export/download tool if available, then import the file into this session's cache or assets directory before using local file tools. Yap does not automatically fetch MCP resources.]", uri)
}
