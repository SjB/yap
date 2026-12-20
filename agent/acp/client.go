package acp

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"slices"
	"strings"
	"syscall"
	"time"

	"boers.email/yap/agent/document"
	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/turn"
	"boers.email/yap/agent/wire"
)

type Client struct {
	cmd     *exec.Cmd
	stdin   io.WriteCloser
	encoder *json.Encoder
	frames  chan frame
	done    chan struct{}
	session string
	cwd     string
	images  bool
	nextID  int
}

type frame struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
	err     error
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

const (
	setupTimeout  = 20 * time.Second
	cancelTimeout = 5 * time.Second
)

func (c *Client) start(command []string, cwd string) error {
	c.cmd = exec.Command(command[0], command[1:]...)
	c.cmd.Dir = cwd
	c.cmd.Stderr = os.Stderr
	c.cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	in, err := c.cmd.StdinPipe()
	if err != nil {
		return err
	}
	out, err := c.cmd.StdoutPipe()
	if err != nil {
		_ = in.Close()
		return err
	}
	if err := c.cmd.Start(); err != nil {
		_ = in.Close()
		_ = out.Close()
		return err
	}
	wire.Track(c.cmd.Process.Pid)
	c.stdin, c.encoder = in, json.NewEncoder(in)
	c.frames, c.done = make(chan frame, 8), make(chan struct{})
	go c.read(out)
	return nil
}

func (c *Client) read(out io.Reader) {
	defer close(c.frames)
	scanner := bufio.NewScanner(out)
	scanner.Buffer(make([]byte, 4096), 16*1024*1024)
	for scanner.Scan() {
		var f frame
		if err := json.Unmarshal(scanner.Bytes(), &f); err != nil || f.JSONRPC != "2.0" {
			f = frame{err: errors.New("invalid ACP JSON-RPC record")}
		}
		select {
		case c.frames <- f:
		case <-c.done:
			return
		}
		if f.err != nil {
			return
		}
	}
	if err := scanner.Err(); err != nil {
		select {
		case c.frames <- frame{err: err}:
		case <-c.done:
		}
	}
}

func (c *Client) Close() {
	if c.stdin == nil {
		return
	}
	close(c.done)
	_ = c.stdin.Close()
	pid := c.cmd.Process.Pid
	_ = syscall.Kill(-pid, syscall.SIGKILL)
	_ = c.cmd.Wait()
	wire.Untrack(pid)
	c.stdin = nil
}

func (c *Client) write(fields map[string]any) error {
	fields["jsonrpc"] = "2.0"
	if pipe, ok := c.stdin.(*os.File); ok {
		_ = pipe.SetWriteDeadline(time.Now().Add(cancelTimeout))
	}
	if err := c.encoder.Encode(fields); err != nil {
		return fmt.Errorf("write to ACP agent: %w", err)
	}
	return nil
}

func (c *Client) request(method string, params any) (string, error) {
	c.nextID++
	return fmt.Sprint(c.nextID), c.write(map[string]any{"id": c.nextID, "method": method, "params": params})
}

func (c *Client) answer(id json.RawMessage, result any) error {
	return c.write(map[string]any{"id": id, "result": result})
}

func (c *Client) unsupported(f frame) error {
	return c.write(map[string]any{"id": f.ID, "error": rpcError{Code: -32601, Message: "Unsupported ACP client method"}})
}

func (c *Client) setupRequest(ctx context.Context, method string, params, result any) error {
	id, err := c.request(method, params)
	if err != nil {
		return err
	}
	for {
		select {
		case <-ctx.Done():
			return fmt.Errorf("ACP %s: %w", method, ctx.Err())
		case f, ok := <-c.frames:
			if err := frameError(f, ok); err != nil {
				return err
			}
			if f.Method == "" && string(f.ID) == id {
				return f.decode(result)
			}
			if f.Method != "" && f.ID != nil {
				if err := c.unsupported(f); err != nil {
					return err
				}
			}
		}
	}
}

func frameError(f frame, ok bool) error {
	if !ok {
		return errors.New("ACP agent closed its output")
	}
	return f.err
}

func (f frame) decode(result any) error {
	if f.Error != nil {
		if f.Error.Code == -32000 {
			return fmt.Errorf("ACP agent requires authentication. Sign in with the agent in a terminal: %s", f.Error.Message)
		}
		return fmt.Errorf("ACP error %d: %s", f.Error.Code, f.Error.Message)
	}
	if err := json.Unmarshal(f.Result, result); err != nil {
		return fmt.Errorf("invalid ACP response: %w", err)
	}
	return nil
}

func (c *Client) initialize(ctx context.Context, command []string, cwd string) error {
	if err := c.start(command, cwd); err != nil {
		return fmt.Errorf("start ACP agent: %w", err)
	}
	ctx, cancel := context.WithTimeout(ctx, setupTimeout)
	defer cancel()
	var initialized struct {
		Version      int `json:"protocolVersion"`
		Capabilities struct {
			Prompt struct {
				Image bool `json:"image"`
			} `json:"promptCapabilities"`
		} `json:"agentCapabilities"`
	}
	if err := c.setupRequest(ctx, "initialize", map[string]any{
		"protocolVersion": 1, "clientCapabilities": map[string]any{},
		"clientInfo": map[string]any{"name": "yap", "version": "0.1"},
	}, &initialized); err != nil {
		return err
	}
	if initialized.Version != 1 {
		return fmt.Errorf("unsupported ACP version %d (want 1)", initialized.Version)
	}
	var session struct {
		ID string `json:"sessionId"`
	}
	if err := c.setupRequest(ctx, "session/new", map[string]any{"cwd": cwd, "mcpServers": []any{}}, &session); err != nil {
		return err
	}
	if session.ID == "" {
		return errors.New("ACP agent returned no session ID")
	}
	c.session, c.cwd = session.ID, cwd
	c.images = initialized.Capabilities.Prompt.Image
	return nil
}

// Run sends the trailing user draft. One Client belongs to one open Yap buffer.
func (c *Client) Run(ctx context.Context, command []string, cwd, transcript, extra string) (err error) {
	doc := document.Parse(transcript)
	if len(doc.Headings) == 0 || doc.Headings[len(doc.Headings)-1].Role != "user" {
		return errors.New("ACP needs a trailing user prompt")
	}
	start := doc.Headings[len(doc.Headings)-1].Line - 1
	messages := document.Messages(strings.Join(doc.Lines[start:], "\n"))
	if len(messages) != 1 || messages[0].Role != "user" {
		return errors.New("write a message under # @user before sending to ACP")
	}
	prompt := messages[0].Content
	if strings.TrimSpace(extra) != "" {
		prompt += "\n\n" + extra
	}
	parts, err := turn.UserParts(prompt)
	if err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	defer func() {
		if err != nil {
			c.Close()
		}
	}()
	switch {
	case c.session == "":
		if err := c.initialize(ctx, command, cwd); err != nil {
			return err
		}
	case c.stdin == nil:
		return errors.New("ACP session ended; open a new ACP session")
	case c.cwd != cwd:
		return errors.New("working directory changed; open a new ACP session")
	}
	blocks := make([]map[string]string, 0, len(parts))
	for _, part := range parts {
		if part.Type == llm.PartText {
			blocks = append(blocks, map[string]string{"type": "text", "text": part.Text})
		} else if part.Type == llm.PartImage {
			if !c.images {
				return errors.New("this ACP agent does not accept images")
			}
			mimeType, data, _ := strings.Cut(strings.TrimPrefix(part.URL, "data:"), ";base64,")
			blocks = append(blocks, map[string]string{"type": "image", "mimeType": mimeType, "data": data})
		}
	}
	return c.prompt(ctx, blocks)
}

type permission struct {
	rpcID  json.RawMessage
	id     string
	tool   string
	detail string
	allow  string
	reject string
}

func (c *Client) permissionRequest(f frame, display *display) (*permission, error) {
	var req struct {
		Session string     `json:"sessionId"`
		Tool    toolUpdate `json:"toolCall"`
		Options []struct {
			ID   string `json:"optionId"`
			Kind string `json:"kind"`
		} `json:"options"`
	}
	if err := json.Unmarshal(f.Params, &req); err != nil || req.Session != c.session {
		return nil, c.permissionReply(f.ID, "")
	}
	tool := display.tools[req.Tool.ID].merge(req.Tool)
	p := &permission{rpcID: f.ID, tool: tool.label(), detail: tool.detail()}
	for _, o := range req.Options {
		switch o.Kind {
		case "allow_once":
			if p.allow == "" {
				p.allow = o.ID
			}
		case "reject_once":
			if p.reject == "" {
				p.reject = o.ID
			}
		}
	}
	if p.allow == "" || p.reject == "" || p.allow == p.reject {
		return nil, c.permissionReply(f.ID, p.reject)
	}
	return p, nil
}

func (c *Client) permissionReply(id json.RawMessage, option string) error {
	outcome := map[string]string{"outcome": "cancelled"}
	if option != "" {
		outcome = map[string]string{"outcome": "selected", "optionId": option}
	}
	return c.answer(id, map[string]any{"outcome": outcome})
}

func (c *Client) prompt(ctx context.Context, blocks []map[string]string) error {
	id, err := c.request("session/prompt", map[string]any{
		"sessionId": c.session, "prompt": blocks,
	})
	if err != nil {
		return err
	}
	display := newDisplay()
	defer display.finish()
	var pending []*permission
	var timer *time.Timer
	var timeout <-chan time.Time
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	stop := ctx.Done()
	for {
		select {
		case <-stop:
			stop = nil
			timer = time.NewTimer(cancelTimeout)
			timeout = timer.C
			if err := c.write(map[string]any{"method": "session/cancel", "params": map[string]string{"sessionId": c.session}}); err != nil {
				return context.Canceled
			}
			for _, p := range pending {
				if err := c.permissionReply(p.rpcID, ""); err != nil {
					return context.Canceled
				}
			}
			pending = nil
		case <-timeout:
			return context.Canceled
		case reply := <-wire.ApprovalReplies:
			if len(pending) == 0 || pending[0].id != reply.ID || ctx.Err() != nil {
				continue
			}
			p := pending[0]
			option := p.reject
			if reply.Approved && !reply.Auto {
				option = p.allow
			}
			if err := c.permissionReply(p.rpcID, option); err != nil {
				return err
			}
			pending = slices.Delete(pending, 0, 1)
			if len(pending) != 0 {
				pending[0].emit()
			}
		case f, ok := <-c.frames:
			if err := frameError(f, ok); err != nil {
				if ctx.Err() != nil {
					return context.Canceled
				}
				return err
			}
			switch {
			case f.Method == "session/update" && f.ID == nil:
				display.update(c.session, f.Params)
			case f.Method == "session/request_permission" && f.ID != nil:
				if ctx.Err() != nil || len(pending) >= 16 {
					if err := c.permissionReply(f.ID, ""); err != nil {
						return err
					}
					continue
				}
				p, err := c.permissionRequest(f, display)
				if err != nil {
					return err
				}
				if p != nil {
					if len(pending) == 0 {
						p.emit()
					}
					pending = append(pending, p)
				}
			case f.Method != "" && f.ID != nil:
				if err := c.unsupported(f); err != nil {
					return err
				}
			case f.Method == "" && string(f.ID) == id:
				if ctx.Err() != nil {
					return context.Canceled
				}
				var result struct {
					StopReason string `json:"stopReason"`
				}
				if err := f.decode(&result); err != nil {
					return err
				}
				if len(pending) > 0 {
					return errors.New("ACP agent finished with permissions still pending")
				}
				switch result.StopReason {
				case "end_turn":
					return nil
				case "cancelled":
					return context.Canceled
				default:
					return fmt.Errorf("ACP agent stopped: %q", result.StopReason)
				}
			}
		}
	}
}

func (p *permission) emit() {
	p.id = wire.EmitManualApprovalRequest(p.detail, p.tool, "External ACP agent requests permission for this action")
}
