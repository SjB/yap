package mcp

import (
	"encoding/json"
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
				} `json:"resource"`
			}
			if json.Unmarshal(raw, &r) == nil && r.Resource.Text != "" {
				texts = append(texts, r.Resource.Text)
			} else {
				unsupported = append(unsupported, kind.Type)
			}
		case "image", "audio", "resource_link":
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

	if len(unsupported) > 0 {
		out += "\n[unsupported content: " + strings.Join(unsupported, ", ") + "]"
	}

	// utils.MaxBytes caps a tool result before it enters context and the audit
	// log, matching the other content-bearing tools.
	return utils.CapNotice(out, utils.MaxBytes, "\n[truncated]")
}
