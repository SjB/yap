// Package goai adapts the GoAI SDK to Yap's provider surface. It is the only
// package in the repository that imports github.com/zendev-sh/goai (and its
// provider subpackages); the agent loop and tools only see Yap-owned types.
package goai

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"time"

	sdk "github.com/zendev-sh/goai"
	"github.com/zendev-sh/goai/provider"
	"github.com/zendev-sh/goai/provider/anthropic"
	"github.com/zendev-sh/goai/provider/compat"
	"github.com/zendev-sh/goai/provider/deepseek"
	"github.com/zendev-sh/goai/provider/google"
	"github.com/zendev-sh/goai/provider/openai"

	"boers.email/yap/agent/llm"
	"boers.email/yap/agent/wire"
)

// NewProvider builds an llm.Provider for the named provider. Native provider
// packages are used for openai/anthropic/google/gemini/deepseek; any other
// name with a base_url falls back to the OpenAI-compatible provider.
func NewProvider(cfg llm.ProviderConfig) (llm.Provider, error) {
	if cfg.Name == "" {
		return nil, fmt.Errorf("provider name is empty")
	}
	switch cfg.Name {
	case "openai", "anthropic", "google", "gemini", "deepseek":
		// native providers carry their own default base URLs
	default:
		if cfg.BaseURL == "" {
			return nil, fmt.Errorf("unsupported provider %q (base_url required)", cfg.Name)
		}
	}
	return &providerImpl{
		name:        cfg.Name,
		baseURL:     strings.TrimRight(cfg.BaseURL, "/"),
		apiKey:      cfg.APIKey,
		token:       cfg.Token,
		authOptions: cfg.AuthOptions,
		options:     cfg.Options,
	}, nil
}

// tokenSource adapts Yap's token callback to the SDK's TokenSource interface,
// so llm.ProviderConfig never has to import the SDK.
type tokenSource func(ctx context.Context) (string, error)

func (f tokenSource) Token(ctx context.Context) (string, error) { return f(ctx) }

// isNetworkError reports transport/connectivity failures (timeout, reset,
// refused, DNS), which are surfaced as network errors to the UI.
func isNetworkError(err error) bool {
	// Context errors are intentional cancellations, not network errors.
	if errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		return false
	}
	var netErr net.Error
	if errors.As(err, &netErr) {
		return true
	}
	// Fallback: string match for common network error messages that may be
	// wrapped in a way that no longer implements net.Error (a proxy or custom
	// round-tripper), so Classify reports network rather than internal.
	msg := err.Error()
	return strings.Contains(msg, "connection reset by peer") ||
		strings.Contains(msg, "connection refused") ||
		strings.Contains(msg, "TLS handshake timeout") ||
		strings.Contains(msg, "no such host") ||
		strings.Contains(msg, "i/o timeout")
}

// outOfCredit reports a quota/billing failure dressed as a 429. Providers use
// one status for two unrelated conditions: too many requests, which waiting
// fixes, and exhausted credit, which it does not. Only the ResponseBody
// distinguishes them reliably (OpenAI's message text does not carry the
// `insufficient_quota` code), so match the body too.
func outOfCredit(err error) bool {
	var apiErr *sdk.APIError
	if !errors.As(err, &apiErr) || apiErr.StatusCode != http.StatusTooManyRequests {
		return false
	}
	haystack := strings.ToLower(apiErr.Message + " " + apiErr.ResponseBody)
	for _, needle := range []string{
		"insufficient_quota",
		"exceeded your current quota",
		"credit balance is too low",
		"out of credit",
	} {
		if strings.Contains(haystack, needle) {
			return true
		}
	}
	return false
}

// transient reports whether another attempt could plausibly succeed, which is
// what the `retryable` hint on the wire means: the adapter already retried this
// class of failure (retryAttempts) and gave up, so a manual resend is worth a
// try. It mirrors the SDK's own predicate — an API error the SDK flagged as
// retryable, or a transport failure — minus the conditions no delay fixes.
func transient(err error) bool {
	if err == nil || errors.Is(err, context.DeadlineExceeded) || errors.Is(err, context.Canceled) {
		return false
	}
	var apiErr *sdk.APIError
	if errors.As(err, &apiErr) {
		return apiErr.IsRetryable && !outOfCredit(err)
	}
	return isNetworkError(err)
}

// Classify maps a provider error onto Yap's wire error codes (utils.Code*)
// plus a small machine-readable data payload, so the frontend branches on a
// code instead of string-matching the message. APIError first (its status
// code separates auth from rate-limit), then the context-overflow sentinel,
// then network-level errors; anything else is an internal error.
func Classify(err error) (int, map[string]any) {
	if err == nil {
		return wire.CodeInternal, nil
	}
	var apiErr *sdk.APIError
	if errors.As(err, &apiErr) {
		data := map[string]any{"status": apiErr.StatusCode}
		if transient(err) {
			data["retryable"] = true
		}
		switch apiErr.StatusCode {
		case http.StatusUnauthorized, http.StatusForbidden:
			return wire.CodeAuth, data
		case http.StatusTooManyRequests:
			// Exhausted credit arrives as a 429 but is not a rate limit: the
			// fix is a payment, not a pause, so it gets its own code.
			if outOfCredit(err) {
				return wire.CodeOutOfCredit, data
			}
			return wire.CodeRateLimited, data
		default:
			// A retryable server-side failure (5xx) is a provider error, not
			// an internal bug; keep it distinct from transport (CodeNetwork).
			if apiErr.IsRetryable {
				return wire.CodeProviderServer, data
			}
			return wire.CodeInternal, data
		}
	}
	var overflow *sdk.ContextOverflowError
	if errors.As(err, &overflow) {
		return wire.CodeContextOverflow, nil
	}
	if isNetworkError(err) {
		return wire.CodeNetwork, nil
	}
	return wire.CodeInternal, nil
}

// retryAttempts bounds retries of a request that failed before any chunk of a
// response was consumed. The SDK applies them (WithMaxRetries) around the call
// that opens the stream and nothing else, which is what makes retrying safe
// here: the document never saw a byte of a discarded attempt, so an interrupted
// reply is never replayed or doubled. Backoff is the SDK's too (2s/4s/8s,
// jittered, honouring Retry-After) — Yap keeps no second schedule, because two
// would multiply into twelve attempts.
var retryAttempts = 3 // var, so tests can shorten the budget

// retryObserver records each retry as an event, so a six-second pause between
// the prompt and the first token is explicable afterwards (audit log) and while
// it happens (winbar). The SDK calls it before sleeping, so the reported delay
// is the one about to elapse.
func retryObserver(attempt int, err error, delay time.Duration) {
	ev := map[string]any{
		"type":     "retry",
		"attempt":  attempt + 1,
		"of":       retryAttempts,
		"delay_ms": delay.Milliseconds(),
		"error":    err.Error(),
	}
	var apiErr *sdk.APIError
	if errors.As(err, &apiErr) {
		ev["status"] = apiErr.StatusCode
	}
	wire.EmitEvent(ev)
}

// failFastModel narrows the SDK's retry predicate where its status-code
// heuristic is too broad. A 429 carries both rate limiting (wait, then retry)
// and exhausted credit (no wait helps); retrying the second spends every
// backoff to reach the error the user needed immediately. Wrapping the SDK's
// retry unit is enough; the embedded model keeps every other method, and
// Capabilities is forwarded explicitly because an embedded interface only
// promotes its own method set.
type failFastModel struct{ provider.LanguageModel }

func (m failFastModel) Capabilities() provider.ModelCapabilities {
	return provider.ModelCapabilitiesOf(m.LanguageModel)
}

func (m failFastModel) DoStream(ctx context.Context, params provider.GenerateParams) (*provider.StreamResult, error) {
	res, err := m.LanguageModel.DoStream(ctx, params)
	return res, failFast(err)
}

// failFast clears the retryable flag on an error the SDK must not retry. A copy
// is returned rather than mutating the provider's error, which may be shared.
func failFast(err error) error {
	var apiErr *sdk.APIError
	if err == nil || !errors.As(err, &apiErr) || !outOfCredit(err) {
		return err
	}
	return &sdk.APIError{
		Message:         apiErr.Message,
		StatusCode:      apiErr.StatusCode,
		IsRetryable:     false,
		ResponseBody:    apiErr.ResponseBody,
		ResponseHeaders: apiErr.ResponseHeaders,
	}
}

type providerImpl struct {
	name    string
	baseURL string
	apiKey  string
	// token, when set, is a refreshable login token (a subscription/plan
	// login); it replaces the static API key.
	token func(ctx context.Context) (string, error)
	// authOptions are request options the login route requires (nil for
	// API-key providers).
	authOptions map[string]any
	// options are extra provider request options from settings.json, passed
	// through verbatim to every request (e.g. OpenAI reasoning_effort).
	options map[string]any
}

func (p *providerImpl) Model(modelID string) llm.LanguageModel {
	var m provider.LanguageModel
	switch p.name {
	case "openai":
		var opts []openai.Option
		switch {
		case p.token != nil:
			// Sign in with ChatGPT: the SDK refreshes and sends this token as
			// the bearer credential, exactly as the public API expects.
			opts = append(opts, openai.WithTokenSource(tokenSource(p.token)))
		case p.apiKey != "":
			opts = append(opts, openai.WithAPIKey(p.apiKey))
		}
		if p.baseURL != "" {
			opts = append(opts, openai.WithBaseURL(p.baseURL))
		}
		m = openai.Chat(modelID, opts...)
	case "anthropic":
		var opts []anthropic.Option
		if p.token != nil {
			opts = append(opts, anthropic.WithTokenSource(tokenSource(p.token)))
		} else if p.apiKey != "" {
			opts = append(opts, anthropic.WithAPIKey(p.apiKey))
		}
		if p.baseURL != "" {
			opts = append(opts, anthropic.WithBaseURL(p.baseURL))
		}
		m = anthropic.Chat(modelID, opts...)
	case "google", "gemini":
		var opts []google.Option
		if p.token != nil {
			opts = append(opts, google.WithTokenSource(tokenSource(p.token)))
		} else if p.apiKey != "" {
			opts = append(opts, google.WithAPIKey(p.apiKey))
		}
		if p.baseURL != "" {
			opts = append(opts, google.WithBaseURL(p.baseURL))
		}
		m = google.Chat(modelID, opts...)
	case "deepseek":
		var opts []deepseek.Option
		if p.token != nil {
			opts = append(opts, deepseek.WithTokenSource(tokenSource(p.token)))
		} else if p.apiKey != "" {
			opts = append(opts, deepseek.WithAPIKey(p.apiKey))
		}
		if p.baseURL != "" {
			opts = append(opts, deepseek.WithBaseURL(p.baseURL))
		}
		m = deepseek.Chat(modelID, opts...)
	default:
		var opts []compat.Option
		if p.token != nil {
			opts = append(opts, compat.WithTokenSource(tokenSource(p.token)))
		} else if p.apiKey != "" {
			opts = append(opts, compat.WithAPIKey(p.apiKey))
		}
		opts = append(opts, compat.WithBaseURL(p.baseURL))
		m = compat.Chat(modelID, opts...)
	}
	return &modelImpl{model: failFastModel{m}, name: p.name, authOptions: p.authOptions, options: p.options}
}

type modelImpl struct {
	model provider.LanguageModel
	name  string
	// authOptions are request options the login route requires (e.g.
	// store=false for ChatGPT plan usage), merged into every request.
	authOptions map[string]any
	// options are extra provider request options from settings.json,
	// passed through verbatim to every request (e.g. OpenAI reasoning_effort).
	options map[string]any
}

// mergeProviderOptions combines the login route's required options with the
// user's settings.json options into one map for WithProviderOptions, which
// replaces rather than merges. User options win on conflict: the login route
// owns only its requirements (e.g. store=false), so an explicit user setting
// overrides it.
func mergeProviderOptions(authOptions, options map[string]any) map[string]any {
	if len(authOptions) == 0 {
		return options
	}
	if len(options) == 0 {
		return authOptions
	}
	merged := make(map[string]any, len(authOptions)+len(options))
	for k, v := range authOptions {
		merged[k] = v
	}
	for k, v := range options {
		merged[k] = v
	}
	return merged
}

// routeMessages splits the system prompt from the turn messages for one
// provider. OpenAI keeps the system prompt in the message array: the Responses
// API prompt-caches the `input` array but bills top-level `instructions` at
// the uncached rate on every request (Sol/Astra models append them after
// input, beyond cache breakpoints), so the fork's convertToResponsesInput
// emits it as a leading `developer` message. Every other provider receives the
// system prompt as the top-level system field, which is where those backends
// read it.
func routeMessages(name string, msgs []llm.Message) (system []string, rest []provider.Message) {
	rest = make([]provider.Message, 0, len(msgs))
	for _, msg := range msgs {
		if msg.Role == llm.RoleSystem {
			if name == "openai" {
				rest = append(rest, toSDKMessage(msg))
			} else if s := partsText(msg.Content); s != "" {
				system = append(system, s)
			}
			continue
		}
		rest = append(rest, toSDKMessage(msg))
	}
	return system, rest
}

// hasTurnMessage reports whether rest contains anything other than a system
// (developer) message.
func hasTurnMessage(rest []provider.Message) bool {
	for _, msg := range rest {
		if msg.Role != provider.RoleSystem {
			return true
		}
	}
	return false
}

// DoStream runs ONE generation step (no auto tool loop): the agent executes
// tools and calls DoStream again, so the exact ordered assistant parts and
// provider metadata in Result.ResponseMessages survive into the next request.
func (m *modelImpl) DoStream(ctx context.Context, params llm.Params) (*llm.Stream, error) {
	system, rest := routeMessages(m.name, params.Messages)
	// A request with only system messages (an empty user prompt) must still
	// generate: keep an empty user turn so GoAI does not reject the call.
	if !hasTurnMessage(rest) {
		rest = append(rest, sdk.UserMessage(""))
	}

	opts := []sdk.Option{
		sdk.WithMessages(rest...),
		sdk.WithTools(toSDKTools(params.Tools)...),
		sdk.WithMaxSteps(1),
		// Retries live here, one layer only: the SDK retries the request that
		// opens the stream, before any chunk is consumed, so a retried attempt
		// cannot duplicate text the document already has. The agent loop never
		// retries a step, and a failure after the first chunk is final.
		sdk.WithMaxRetries(retryAttempts),
		sdk.WithRetryObserver(retryObserver),
	}
	if len(system) > 0 {
		opts = append(opts, sdk.WithSystem(strings.Join(system, "\n\n")))
	}
	// Anthropic only: cache the stable [tools + system] prefix. Its cache
	// prefix order is tools -> system -> messages, so a breakpoint on the
	// system prompt also covers the tool definitions (the largest part of the
	// prompt for MCP-heavy sessions). The 1h TTL survives gaps between turns
	// (long tool runs, human thinking) that a 5m cache would not. Other
	// providers ignore both options.
	if m.name == "anthropic" {
		opts = append(opts, sdk.WithPromptCaching(true), sdk.WithCacheTTL("1h"))
	}
	provOpts := mergeProviderOptions(m.authOptions, m.options)
	// OpenAI prompt caching on models before GPT-5.6 routes requests by a
	// hash of the prompt prefix; a stable prompt_cache_key keeps the steps of
	// one conversation on the same cache machine. Without it the cache
	// location can flip between steps (identical prefixes hitting different
	// machines), which reads as cache_read flapping 0 <-> full. The fork maps
	// this key straight onto the Responses `prompt_cache_key` field.
	if m.name == "openai" && params.PromptCacheKey != "" {
		if provOpts == nil {
			provOpts = map[string]any{}
		}
		provOpts["prompt_cache_key"] = params.PromptCacheKey
	}
	if len(provOpts) > 0 {
		opts = append(opts, sdk.WithProviderOptions(provOpts))
	}

	ts, err := sdk.StreamText(ctx, m.model, opts...)
	if err != nil {
		return nil, err
	}

	raw := ts.Stream()
	events := make(chan llm.Event, 64)
	stream := llm.NewStream(events)
	go func() {
		defer close(events)
		for ch := range raw {
			switch ch.Type {
			case provider.ChunkReasoning:
				if ch.Text != "" {
					events <- llm.Event{Type: llm.EventReasoning, Text: ch.Text}
				}
			case provider.ChunkText:
				if ch.Text != "" {
					events <- llm.Event{Type: llm.EventText, Text: ch.Text}
				}
			}
		}
		res := ts.Result()
		var r llm.Result
		if err := ts.Err(); err != nil {
			r.Err = err
		}
		r.Text = res.Text
		r.ToolCalls = toLLMToolCalls(res.ToolCalls)
		r.FinishReason = string(res.FinishReason)
		r.Usage = toLLMUsage(m.name, res.TotalUsage)
		r.ResponseMessages = toLLMMessages(res.ResponseMessages)
		stream.SetResult(r)
	}()
	return stream, nil
}

// toLLMUsage maps the SDK's per-provider usage onto Yap's normalized shape.
// Google reports visible output (candidatesTokenCount) and thinking
// (thoughtsTokenCount) separately; both are billed at the output rate, so
// thinking is folded into completion. OpenAI and Anthropic already include
// reasoning inside output_tokens. CacheWriteTokens is Anthropic's cache
// creation (0 for providers that do not report it).
func toLLMUsage(name string, u provider.Usage) llm.Usage {
	completion := u.OutputTokens
	if name == "google" || name == "gemini" {
		completion += u.ReasoningTokens
	}
	return llm.Usage{
		PromptTokens:     u.InputTokens,
		CompletionTokens: completion,
		ReasoningTokens:  u.ReasoningTokens,
		CacheReadTokens:  u.CacheReadTokens,
		CacheWriteTokens: u.CacheWriteTokens,
	}
}

func partsText(parts []llm.Part) string {
	var texts []string
	for _, p := range parts {
		if p.Type == llm.PartText && p.Text != "" {
			texts = append(texts, p.Text)
		}
	}
	return strings.Join(texts, "\n")
}

func toSDKMessage(msg llm.Message) provider.Message {
	content := make([]provider.Part, 0, len(msg.Content))
	for _, p := range msg.Content {
		content = append(content, provider.Part{
			Type:            provider.PartType(p.Type),
			Text:            p.Text,
			URL:             p.URL,
			ToolCallID:      p.ToolCallID,
			ToolName:        p.ToolName,
			ToolInput:       p.ToolInput,
			ToolOutput:      p.ToolOutput,
			CacheControl:    p.CacheControl,
			ProviderOptions: p.ProviderOptions,
		})
	}
	return provider.Message{
		Role:            provider.Role(msg.Role),
		Content:         content,
		ProviderOptions: msg.ProviderOptions,
	}
}

func toSDKTools(tools []llm.Tool) []sdk.Tool {
	if len(tools) == 0 {
		return nil
	}
	out := make([]sdk.Tool, 0, len(tools))
	for _, t := range tools {
		out = append(out, sdk.Tool{
			Name:        t.Name,
			Description: t.Description,
			InputSchema: t.InputSchema,
		})
	}
	return out
}

func toLLMToolCalls(calls []provider.ToolCall) []llm.ToolCall {
	if len(calls) == 0 {
		return nil
	}
	out := make([]llm.ToolCall, 0, len(calls))
	for _, c := range calls {
		out = append(out, llm.ToolCall{
			ID:    c.ID,
			Name:  c.Name,
			Input: c.Input,
		})
	}
	return out
}

func toLLMMessages(msgs []provider.Message) []llm.Message {
	if len(msgs) == 0 {
		return nil
	}
	out := make([]llm.Message, 0, len(msgs))
	for _, m := range msgs {
		content := make([]llm.Part, 0, len(m.Content))
		for _, p := range m.Content {
			content = append(content, llm.Part{
				Type:            llm.PartType(p.Type),
				Text:            p.Text,
				URL:             p.URL,
				ToolCallID:      p.ToolCallID,
				ToolName:        p.ToolName,
				ToolInput:       p.ToolInput,
				ToolOutput:      p.ToolOutput,
				ProviderOptions: p.ProviderOptions,
			})
		}
		out = append(out, llm.Message{
			Role:            llm.Role(m.Role),
			Content:         content,
			ProviderOptions: m.ProviderOptions,
		})
	}
	return out
}
