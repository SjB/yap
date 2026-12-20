package acp

import (
	"bufio"
	"encoding/json"
	"fmt"
	"strings"

	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/render"
	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/wire"
)

type toolUpdate struct {
	ID        string          `json:"toolCallId"`
	Title     string          `json:"title"`
	Kind      string          `json:"kind"`
	Status    string          `json:"status"`
	RawInput  json.RawMessage `json:"rawInput"`
	RawOutput json.RawMessage `json:"rawOutput"`
	Locations []struct {
		Path string `json:"path"`
	} `json:"locations"`
	Content []struct {
		Type    string `json:"type"`
		Path    string `json:"path"`
		Content struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
	} `json:"content"`
}

func (u toolUpdate) label() string {
	if u.Title != "" {
		return safety.Scrub(u.Title)
	}
	if u.Kind != "" {
		return safety.Scrub(u.Kind)
	}
	return "ACP tool"
}

func (u toolUpdate) detail() string {
	items := []string{u.label()}
	for _, loc := range u.Locations {
		items = append(items, loc.Path)
	}
	for _, item := range u.Content {
		if item.Path != "" {
			items = append(items, item.Path)
		}
		if item.Content.Type == "text" {
			items = append(items, item.Content.Text)
		}
	}
	if len(u.RawInput) > 0 && string(u.RawInput) != "null" {
		items = append(items, string(u.RawInput))
	}
	return safety.Scrub(strings.Join(items, "\n"))
}

func (u toolUpdate) merge(update toolUpdate) toolUpdate {
	u.ID = update.ID
	if update.Title != "" {
		u.Title = update.Title
	}
	if update.Kind != "" {
		u.Kind = update.Kind
	}
	if update.Status != "" {
		u.Status = update.Status
	}
	if len(update.RawInput) > 0 && string(update.RawInput) != "null" {
		u.RawInput = update.RawInput
	}
	if len(update.RawOutput) > 0 && string(update.RawOutput) != "null" {
		u.RawOutput = update.RawOutput
	}
	if update.Locations != nil {
		u.Locations = update.Locations
	}
	if update.Content != nil {
		u.Content = update.Content
	}
	return u
}

type display struct {
	prose *render.ProseEscaper
	out   *bufio.Writer
	tail  string
	slots map[string]bool
	tools map[string]toolUpdate
}

func newDisplay() *display {
	d := &display{slots: map[string]bool{}, tools: map[string]toolUpdate{}}
	d.out = bufio.NewWriter(d)
	d.prose = render.NewProseEscaper(d.out)
	return d
}

func (d *display) Write(p []byte) (int, error) {
	if len(p) > 0 {
		d.tail += string(p)
		if len(d.tail) > 2 {
			d.tail = d.tail[len(d.tail)-2:]
		}
	}
	return wire.TextWriter().Write(p)
}

func (d *display) finish() {
	d.prose.Flush()
	if fence := d.prose.FenceCloser(); fence != "" {
		if !strings.HasSuffix(d.tail, "\n") {
			fmt.Fprintln(d.out)
		}
		fmt.Fprintln(d.out, fence)
		d.out.Flush()
		d.prose = render.NewProseEscaper(d.out)
	}
}

func (d *display) update(session string, raw json.RawMessage) {
	var msg struct {
		Session string          `json:"sessionId"`
		Update  json.RawMessage `json:"update"`
	}
	if json.Unmarshal(raw, &msg) != nil || msg.Session != session {
		return
	}
	var update struct {
		Type    string          `json:"sessionUpdate"`
		Content json.RawMessage `json:"content"`
	}
	if json.Unmarshal(msg.Update, &update) != nil {
		return
	}
	switch update.Type {
	case "agent_message_chunk":
		var content struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(update.Content, &content) == nil && content.Type == "text" {
			d.prose.WriteString(content.Text)
		}
	case "tool_call", "tool_call_update":
		var tool toolUpdate
		if json.Unmarshal(msg.Update, &tool) == nil && tool.ID != "" {
			d.tool(tool)
		}
	}
}

func (d *display) tool(tool toolUpdate) {
	finished, seen := d.slots[tool.ID]
	if finished {
		return
	}
	tool = d.tools[tool.ID].merge(tool)
	d.tools[tool.ID] = tool
	if !seen {
		d.finish()
		if d.tail != "" && !strings.HasSuffix(d.tail, "\n\n") {
			if !strings.HasSuffix(d.tail, "\n") {
				fmt.Fprint(d.out, "\n")
			}
			fmt.Fprint(d.out, "\n")
			d.out.Flush()
		}
		var header strings.Builder
		out := bufio.NewWriter(&header)
		args := tool.RawInput
		if len(args) == 0 || string(args) == "null" {
			args = json.RawMessage("{}")
		}
		render.EmitToolHeader(out, llm.ToolCall{ID: tool.ID, Name: tool.label(), Input: args})
		render.EmitToolCloser(out)
		wire.EmitToolSlot(tool.ID, header.String())
		wire.EmitEvent(map[string]any{"type": "tool_call", "id": tool.ID, "name": tool.label(), "args": safety.Scrub(string(args))})
		d.slots[tool.ID] = false
		d.tail = "\n\n"
	}
	switch tool.Status {
	case "in_progress":
		wire.EmitToolSlotRunning(tool.ID)
	case "completed", "failed", "cancelled":
		parts := []string{tool.Status}
		for _, item := range tool.Content {
			if item.Type == "content" && item.Content.Type == "text" && item.Content.Text != "" {
				parts = append(parts, item.Content.Text)
			}
			if item.Type == "diff" && item.Path != "" {
				parts = append(parts, "Changed "+item.Path)
			}
		}
		if len(parts) == 1 && len(tool.RawOutput) != 0 && string(tool.RawOutput) != "null" {
			parts = append(parts, string(tool.RawOutput))
		}
		value := safety.Scrub(strings.Join(parts, "\n\n"))
		var result strings.Builder
		render.EmitToolResult(bufio.NewWriter(&result), value, "")
		wire.EmitToolSlotResult(tool.ID, result.String())
		wire.EmitEvent(map[string]any{"type": "tool_result", "id": tool.ID, "name": tool.label(), "result": value, "bytes": len(value)})
		d.slots[tool.ID] = true
	}
}
