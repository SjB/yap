package turn

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"boers.email/yap/agent/internal/testutil"
	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/mcp"
	"boers.email/yap/agent/tools"
	"boers.email/yap/agent/wire"
)

func TestProviderToolDefsCodemode(t *testing.T) {
	t.Cleanup(func() { tools.SetCodemodeEnabled(false) })
	names := func() []string {
		var out []string
		for _, tool := range providerToolDefs(nil) {
			out = append(out, tool.Name)
		}
		return out
	}
	tools.SetCodemodeEnabled(false)
	if strings.Contains(strings.Join(names(), ","), "codemode") {
		t.Fatal("disabled turn offered codemode")
	}
	tools.SetCodemodeEnabled(true)
	joined := strings.Join(names(), ",")
	if !strings.Contains(joined, "codemode") {
		t.Fatal("enabled turn omitted codemode")
	}
	for _, tool := range providerToolDefs(nil) {
		if tool.Name != "codemode" {
			continue
		}
		if !strings.HasPrefix(tool.Description, "Prefer codemode when one tool call determines the next") {
			t.Errorf("offered description should lead with usage guidance: %s", tool.Description)
		}
		for _, want := range []string{"Promise.allSettled", "Use direct tools for simple one-off calls"} {
			if !strings.Contains(tool.Description, want) {
				t.Errorf("offered description missing %q: %s", want, tool.Description)
			}
		}
	}
	allowed := []string{"codemode", "read"}
	tools.SetCodemodeEnabled(false)
	for _, tool := range providerToolDefs(&allowed) {
		if tool.Name == "codemode" {
			t.Fatal("allowlist cannot offer codemode while disabled")
		}
	}
	tools.SetCodemodeEnabled(true)
	only := []string{"read"}
	for _, tool := range providerToolDefs(&only) {
		if tool.Name == "codemode" {
			t.Fatal("allowlist without codemode still offered it")
		}
	}
	seen := false
	for _, tool := range providerToolDefs(&allowed) {
		if tool.Name == "codemode" {
			seen = true
		}
	}
	if !seen {
		t.Fatal("enabled allowlist omitted codemode")
	}
}

func TestSendOffersAndRunsPiGTwoFileExample(t *testing.T) {
	// Verbatim script from PiG 4bbcaf8, docs/site/docs/codemode.md.
	code, err := os.ReadFile("testdata/pig-two-files.js")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	t.Chdir(dir)
	for name, text := range map[string]string{
		"a.txt": "only-in-a\nsecond\nthird\n",
		"b.txt": "only-in-b\nsecond\n",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0600); err != nil {
			t.Fatal(err)
		}
	}
	args, err := json.Marshal(map[string]string{"code": string(code)})
	if err != nil {
		t.Fatal(err)
	}
	requests := make(chan string, 2)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body json.RawMessage
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		select {
		case requests <- string(body):
		default:
			t.Error("too many model calls")
		}
		if strings.Contains(string(body), `"role":"tool"`) {
			testutil.SSE(w, `{"choices":[{"delta":{"content":"done"}}]}`)
			return
		}
		testutil.SSE(w, fmt.Sprintf(`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"code-1","type":"function","function":{"name":"codemode","arguments":%q}}]},"finish_reason":"tool_calls"}]}`, args))
	}))
	defer srv.Close()
	testutil.WriteConfigJSON(t, fmt.Sprintf(`{"providers":{"mock":{"base_url":%q}}}`, srv.URL+"/v1"))
	var out, frames bytes.Buffer
	old := wire.SetFrameWriter(&frames)
	defer wire.SetFrameWriter(old)
	request := `{"messages":[{"role":"user","content":"Batch two reads"}],"tools":["codemode","read"],"codemode":true}`
	if err := Send("mock", "m1", strings.NewReader(request), &out); err != nil {
		t.Fatal(err)
	}
	if len(requests) != 2 {
		t.Fatalf("expected request and tool result; got %d requests: %s", len(requests), out.String())
	}
	if first := <-requests; !strings.Contains(first, `"name":"codemode"`) || !strings.Contains(first, `"required":["code"]`) {
		t.Fatalf("model did not receive the Code Mode schema: %s", first)
	}
	var second struct {
		Messages []struct{ Role, Content string }
	}
	if err := json.Unmarshal([]byte(<-requests), &second); err != nil {
		t.Fatal(err)
	}
	var results []string
	for _, msg := range second.Messages {
		if msg.Role == "tool" {
			results = append(results, msg.Content)
		}
	}
	want := "{\"a\":3,\"b\":2,\"total\":5}\n<console_output>\nreading both files in one script\n</console_output>"
	if len(results) != 1 || !strings.Contains(results[0], want) || strings.Contains(results[0], "only-in-") {
		t.Fatalf("expected only the PiG example's summary and console output, got %q", results)
	}
	if got := strings.Count(out.String(), "\n<!-- /yap:tool -->\n"); got != 1 {
		t.Fatalf("expected one region, got %d: %s", got, out.String())
	}
	if got := strings.Count(frames.String(), `"type":"codemode_call"`); got != 2 {
		t.Fatalf("expected two nested audit events, got %d: %s", got, frames.String())
	}
}

func TestSendCodemodeImageOutput(t *testing.T) {
	var pngBytes bytes.Buffer
	if err := png.Encode(&pngBytes, image.NewRGBA(image.Rect(0, 0, 2, 3))); err != nil {
		t.Fatal(err)
	}
	data := base64.StdEncoding.EncodeToString(pngBytes.Bytes())
	url := "data:image/png;base64," + data
	// Split the literal so the emitted URL is not present even in the call args.
	args, err := json.Marshal(map[string]string{"code": fmt.Sprintf(`image({type:"image",data:%q + %q}); text("caption"); throw new Error("partial");`, data[:12], data[12:])})
	if err != nil {
		t.Fatal(err)
	}
	requests := make(chan json.RawMessage, 3)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body json.RawMessage
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
			http.Error(w, "bad request", http.StatusBadRequest)
			return
		}
		select {
		case requests <- body:
		default:
			t.Error("too many requests")
		}
		if bytes.Contains(body, []byte(`"role":"tool"`)) {
			testutil.SSE(w, `{"choices":[{"delta":{"content":"done"}}]}`)
			return
		}
		testutil.SSE(w, fmt.Sprintf(`{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"code-img","type":"function","function":{"name":"codemode","arguments":%q}}]},"finish_reason":"tool_calls"}]}`, args))
	}))
	defer srv.Close()
	testutil.WriteConfigJSON(t, fmt.Sprintf(`{"providers":{"mock":{"base_url":%q}}}`, srv.URL+"/v1"))
	var out, frames bytes.Buffer
	old := wire.SetFrameWriter(&frames)
	defer wire.SetFrameWriter(old)
	if err := Send("mock", "m1", strings.NewReader(`{"messages":[{"role":"user","content":"Show the image"}],"tools":["codemode"],"codemode":true}`), &out); err != nil {
		t.Fatal(err)
	}
	if len(requests) != 2 {
		t.Fatalf("expected two model calls, got %d: %s", len(requests), out.String())
	}
	<-requests
	var second struct {
		Messages []struct {
			Role    string
			Content json.RawMessage
		}
	}
	if err := json.Unmarshal(<-requests, &second); err != nil {
		t.Fatal(err)
	}
	messages := second.Messages
	if len(messages) < 2 || messages[len(messages)-2].Role != "tool" || messages[len(messages)-1].Role != "user" {
		t.Fatalf("expected tool result followed by the attachment message: %+v", messages)
	}
	result := string(messages[len(messages)-2].Content)
	if !strings.Contains(result, "caption") || !strings.Contains(result, "Script error") || strings.Contains(result, url) {
		t.Fatalf("unexpected tool result: %s", result)
	}
	var parts []struct {
		Type     string
		ImageURL struct{ URL string } `json:"image_url"`
	}
	if err := json.Unmarshal(messages[len(messages)-1].Content, &parts); err != nil || len(parts) != 2 || parts[1].Type != "image_url" || parts[1].ImageURL.URL != url {
		t.Fatalf("expected an actual provider image part: %+v (%v)", parts, err)
	}
	if strings.Contains(out.String(), data) || strings.Contains(frames.String(), data) || !strings.Contains(out.String(), "Code Mode emitted 1 image") {
		t.Fatal("expected an image placeholder, not emitted base64, in transcript and audit")
	}
}

func TestCodemodeBridgeExposesOnlyCallableTools(t *testing.T) {
	allowed := []string{"codemode", "subagent", "read", "missing_test_tool"}
	callable := codemodeBridge(&allowed).Tools()
	if len(callable) != 1 || callable[0].Name != "read" {
		t.Fatalf("script-visible tools: %v; want [read]", callable)
	}
}

func TestCodemodeDiscoversAndActivatesLazyMCPAlias(t *testing.T) {
	const name = "mcp_dev-radius_search"
	fm := useLazyServer(t, mcp.Tool{
		Name: name, Server: "dev-radius", LocalName: "search",
		Description: "Search for documents in the index.",
		InputSchema: json.RawMessage(`{"type":"object","properties":{"query":{"type":"string"}},"required":["query"]}`),
	})
	allowed := []string{"codemode", "read", name}
	tools.SetCodemodeEnabled(true)
	tools.SetCodemodeBridge(codemodeBridge(&allowed))
	t.Cleanup(func() {
		tools.SetCodemodeEnabled(false)
		tools.SetCodemodeBridge(tools.CodemodeBridge{})
	})
	invoke := func(code string) string {
		args, err := json.Marshal(map[string]string{"code": code})
		if err != nil {
			t.Fatal(err)
		}
		return callTool(llm.ToolCall{Name: "codemode", Input: args}, &allowed).result
	}
	if got := invoke(`
		const ns = await describeNamespace("dev-radius");
		if ("mcp_a_search" in tools || await describeTool("mcp_a_search") !== undefined) throw new Error("disallowed tool exposed");
		try { tools.mcp__dev_radius__unknown({}); } catch (_) {}
		tools.mcp__dev_radius__search({query: "not awaited"});
		return ns.tools;
	`); got != `["mcp__dev_radius__search"]` || fm.active || fm.calls != 0 {
		t.Fatalf("discovery and unawaited calls must not activate a lazy server: result=%q, active=%t, calls=%d", got, fm.active, fm.calls)
	}
	if _, ok := tools.Get(name); ok {
		t.Fatal("discovery registered a direct tool")
	}
	if _, _, err := callNested(context.Background(), "mcp_a_search", json.RawMessage(`{"q":"denied"}`), &allowed); err == nil || fm.active {
		t.Fatalf("disallowed call must not activate: err=%v, active=%t", err, fm.active)
	}
	var frames bytes.Buffer
	old := wire.SetFrameWriter(&frames)
	t.Cleanup(func() { wire.SetFrameWriter(old) })
	got := invoke(`
		const alias = "mcp__dev_radius__search";
		const ns = await describeNamespace("dev-radius");
		const hits = await searchTools("document index", { namespace: "DEV-RADIUS", limit: 1 });
		const described = await describeTool(alias);
		const apiText = await api("dev-radius.search", { namespace: "dev-radius" });
		if (ALL_TOOLS.map(t => t.name).sort().join() !== alias + ",read" ||
		    ns.tools.join() !== alias || hits.length !== 1 || hits[0].name !== alias ||
		    !(alias in tools) || !("mcp_dev-radius_search" in tools) || "mcp_a_search" in tools ||
		    await describeTool("mcp_a_search") !== undefined ||
		    (await searchTools("index", { namespace: "nonexistent" })).length !== 0 ||
		    !described.includes("query: string") || !apiText.includes(alias + "(args:")) {
		  throw new Error("unexpected discovery results");
		}
		try { tools.rea; throw new Error("missing tool did not throw"); }
		catch (error) { if (!error.message.includes("Did you mean tools.read?")) throw error; }
		await tools[alias]({query: "flat"});
		return await tools.mcp.dev_radius.search({query: "nested"});
	`)
	if !strings.Contains(got, "answer") || strings.HasPrefix(got, "error:") || fm.calls != 2 || fm.activations != 1 ||
		strings.Count(frames.String(), `"name":"`+name+`"`) != 2 {
		t.Fatalf("result=%q, calls=%d, activations=%d, audit=%s", got, fm.calls, fm.activations, frames.String())
	}
	if _, ok := tools.Get(name); !ok {
		t.Fatal("first call did not register the activated tool")
	}
}

func TestCodemodeStructuredBashResult(t *testing.T) {
	allowed := []string{"codemode", "bash"}
	tools.SetCodemodeEnabled(true)
	tools.SetCodemodeBridge(codemodeBridge(&allowed))
	t.Cleanup(func() {
		tools.SetCodemodeEnabled(false)
		tools.SetCodemodeBridge(tools.CodemodeBridge{})
	})
	old := wire.SetFrameWriter(io.Discard)
	t.Cleanup(func() { wire.SetFrameWriter(old) })
	invoke := func(code string) string {
		t.Helper()
		args, err := json.Marshal(map[string]string{"code": code})
		if err != nil {
			t.Fatal(err)
		}
		return callTool(llm.ToolCall{Name: "codemode", Input: args}, &allowed).result
	}
	got := invoke(`
		const sig = await api("bash");
		if (!sig.includes("exit_code: number")) throw new Error(sig);
		const r = await tools.bash({command: "echo out; echo err >&2; exit 7"});
		return [r.output, r.exit_code, r.truncated, typeof r.wall_time_seconds, "full_output_path" in r];
	`)
	if want := `["out\nerr\n",7,false,"number",false]`; got != want {
		t.Fatalf("script result = %q, want %s", got, want)
	}
	got = invoke(`
		const r = await tools.bash({command: "seq 1 5000"});
		return [r.truncated, r.output.split("\n")[0], r.output.trimEnd().endsWith("\n5000")];
	`)
	if got != `[false,"1",true]` {
		t.Fatalf("script should get more than the direct display cap: %s", got)
	}
	got = invoke(`
		const r = await tools.bash({command: "echo first; seq 1 200000; echo last"});
		return [r.truncated, r.output.startsWith("first\n"), r.output.includes(" bytes omitted ...]"), r.output.endsWith("last\n"), r.full_output_path];
	`)
	var check []json.RawMessage
	if err := json.Unmarshal([]byte(got), &check); err != nil || len(check) != 5 || !strings.HasPrefix(got, `[true,true,true,true,`) {
		t.Fatalf("large output summary = %q", got)
	}
	var path string
	if err := json.Unmarshal(check[4], &path); err != nil || path == "" {
		t.Fatalf("missing full output path: %s", got)
	}
	t.Cleanup(func() { _ = os.Remove(path) })
	if info, err := os.Stat(path); err != nil || info.Size() <= 1<<20 {
		t.Fatalf("full log not retained: %v, %v", info, err)
	}
	if got := invoke(`try { await tools.bash({command: "sleep 5", timeout: 1}); } catch (e) { return e.message.includes("timed out"); }`); got != "true" {
		t.Fatalf("timeout should reject, got %q", got)
	}
}

func TestCodemodeStructuredMCPResult(t *testing.T) {
	fm := useLazyServer(t)
	fm.callResult = &mcp.Result{
		Content:           []json.RawMessage{json.RawMessage(`{"type":"text","text":"lookup failed; api_key=only-for-redaction"}`)},
		StructuredContent: json.RawMessage(`{"attempt":3,"retry":false,"secret":{"access_token":{"value":"never-visible"}},"note":"Bearer\u0020abcdefghij"}`),
		IsError:           true,
	}
	call := searchCall()
	if err := autoactivateMCP(call.Name); err != nil {
		t.Fatal(err)
	}
	allowed := []string{"codemode", call.Name}
	tools.SetCodemodeEnabled(true)
	tools.SetCodemodeBridge(codemodeBridge(&allowed))
	t.Cleanup(func() {
		tools.SetCodemodeEnabled(false)
		tools.SetCodemodeBridge(tools.CodemodeBridge{})
	})
	var frames bytes.Buffer
	old := wire.SetFrameWriter(&frames)
	t.Cleanup(func() { wire.SetFrameWriter(old) })
	invoke := func(code string) string {
		t.Helper()
		args, err := json.Marshal(map[string]string{"code": code})
		if err != nil {
			t.Fatal(err)
		}
		return callTool(llm.ToolCall{Name: "codemode", Input: args}, &allowed).result
	}
	got := invoke(`
		const sig = await api("mcp_a_search");
		if (!sig.includes("structuredContent?: unknown")) throw new Error(sig);
		// Results use the host's JSON parser, not a script-replaceable hook.
		JSON.parse = () => { throw new Error("unexpected parser"); };
		const value = await tools.mcp_a_search({q: "book"});
		const d = value.structuredContent;
		return [value.isError, value.content[0].text, d.attempt, d.retry, d.secret.access_token, d.note];
	`)
	want := `[true,"lookup failed; api_key=[REDACTED]",3,false,"[REDACTED]","[REDACTED]"]`
	if got != want || fm.calls != 1 {
		t.Fatalf("script result = %q, calls = %d; want %s, one call", got, fm.calls, want)
	}
	if strings.Contains(frames.String(), "only-for-redaction") || !strings.Contains(frames.String(), `"type":"codemode_call"`) {
		t.Fatalf("unexpected audit frames: %s", frames.String())
	}
	if got := callTool(call, &allowed).result; got != "Error: lookup failed; api_key=[REDACTED]" {
		t.Fatalf("direct result = %q", got)
	}
	if got := invoke(`return await tools.mcp_a_search({})`); !strings.HasPrefix(got, "error:") || fm.calls != 2 {
		t.Fatalf("invalid call = %q, calls = %d", got, fm.calls)
	}
	fm.callResult.StructuredContent = json.RawMessage(`{"payload":"` + strings.Repeat("x", maxScriptToolJSON) + `"}`)
	if got := invoke(`try { await tools.mcp_a_search({q: "book"}); } catch (e) { return e.message; }`); got != "structured tool result exceeds 1 MiB" {
		t.Fatalf("oversized structured result should reject, got %q", got)
	}
	fm.callErr = errors.New("transport unavailable")
	if got := invoke(`try { await tools.mcp_a_search({q: "book"}); } catch (e) { return e.message; }`); got != "transport unavailable" {
		t.Fatalf("transport failure should reject, got %q", got)
	}
}

func TestCallToolPreservesCodemodePartialOutput(t *testing.T) {
	tools.SetCodemodeEnabled(true)
	t.Cleanup(func() { tools.SetCodemodeEnabled(false) })
	got := callTool(llm.ToolCall{Name: "codemode", Input: json.RawMessage(`{"code":"text('partial'); console.log('log'); throw new Error('boom')"}`)}, nil)
	want := "partial\n<console_output>\nlog\n</console_output>\n\nScript error:\nScript failed: Error: boom"
	if got.result != want || got.outcome == nil {
		t.Fatalf("result = %q, outcome = %+v; want %q and a failure outcome", got.result, got.outcome, want)
	}
}

func TestCallToolRefusesDisabledCodemode(t *testing.T) {
	tools.SetCodemodeEnabled(false)
	t.Cleanup(func() { tools.SetCodemodeEnabled(false) })
	got := callTool(llm.ToolCall{Name: "codemode", Input: json.RawMessage(`{"code":"return 1"}`)}, nil)
	if !strings.HasPrefix(got.result, "error: codemode is disabled") {
		t.Fatalf("call: %q", got.result)
	}
	unknown := callTool(llm.ToolCall{Name: "missing_test_tool", Input: json.RawMessage(`{}`)}, nil)
	if strings.Contains(unknown.result, "codemode") {
		t.Fatalf("disabled tool advertised: %s", unknown.result)
	}
}

func TestCallNestedGatesAndAudits(t *testing.T) {
	const schema = `{"type":"object","properties":{"text":{"type":"string"}}}`
	if err := tools.RegisterRaw("codemode_probe", "probe", json.RawMessage(schema), func(json.RawMessage) (string, string, error) {
		return "api_key=supersecretvalue", "", nil
	}); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { tools.UnregisterPrefix("codemode_probe") })

	var frames bytes.Buffer
	old := wire.SetFrameWriter(&frames)
	oldReplies := wire.ApprovalReplies
	wire.ApprovalReplies = nil
	t.Cleanup(func() {
		wire.SetFrameWriter(old)
		wire.ApprovalReplies = oldReplies
	})

	got, _, err := callNested(context.Background(), "codemode_probe", json.RawMessage(`{}`), nil)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(got, "supersecretvalue") || !strings.Contains(got, "[REDACTED]") {
		t.Fatalf("scrub: %q", got)
	}
	text := frames.String()
	if !strings.Contains(text, `"type":"codemode_call"`) || strings.Contains(text, `"type":"tool_call"`) {
		t.Fatalf("frames: %s", text)
	}
	if strings.Contains(text, "supersecretvalue") {
		t.Fatalf("event leaked secret: %s", text)
	}

	frames.Reset()
	only := []string{"read"}
	if _, _, err := callNested(context.Background(), "codemode_probe", json.RawMessage(`{}`), &only); err == nil || !strings.Contains(err.Error(), "unknown tool") {
		t.Fatalf("allowlist: %v", err)
	}
	if _, _, err := callNested(context.Background(), "codemode", json.RawMessage(`{"code":"return 1"}`), nil); err == nil || !strings.Contains(err.Error(), "cannot call codemode") {
		t.Fatalf("recursion: %v", err)
	}
	if _, _, err := callNested(context.Background(), "subagent", json.RawMessage(`{"system":"s","task":"t","tools":["read"]}`), nil); err == nil || !strings.Contains(err.Error(), "cannot call subagent") {
		t.Fatalf("subagent: %v", err)
	}
	if _, _, err := callNested(context.Background(), "read", json.RawMessage(`{"path":"~/.ssh/id_ed25519"}`), nil); err == nil || !strings.Contains(err.Error(), "approval requires yap serve") {
		t.Fatalf("guard for PiG read path: %v", err)
	}
	if strings.Contains(frames.String(), `"type":"tool_call"`) {
		t.Fatalf("nested refusal emitted tool_call: %s", frames.String())
	}
}
