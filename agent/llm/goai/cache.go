package goai

import (
	"crypto/rand"
	"maps"

	sdk "github.com/zendev-sh/goai"
	"github.com/zendev-sh/goai/provider"

	"boers.email/yap/agent/llm"
)

// routeMessages keeps the system prompt in the message array for OpenAI (the
// Responses API caches `input` but bills top-level `instructions` uncached),
// and moves it to the top-level system field for every other provider.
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

// cacheOptions owns provider cache policy; the caller supplies session identity.
func (m *modelImpl) cacheOptions(sessionKey string) []sdk.Option {
	var opts []sdk.Option
	// Cache Anthropic's tools + system prefix for gaps between turns.
	if m.name == "anthropic" {
		opts = append(opts, sdk.WithPromptCaching(true), sdk.WithCacheTTL("1h"))
	}
	provOpts := mergeProviderOptions(m.authOptions, m.options)
	if m.name == "openai" && sessionKey != "" {
		// mergeProviderOptions may return shared configuration; never mutate it.
		provOpts = maps.Clone(provOpts)
		if provOpts == nil {
			provOpts = map[string]any{}
		}
		provOpts["prompt_cache_key"] = sessionKey
		if m.chatgpt {
			opts = append(opts, sdk.WithHeaders(map[string]string{
				"session-id":          sessionKey,
				"thread-id":           sessionKey,
				"x-client-request-id": sessionKey,
			}))
		}
	}
	if m.name == "opencode-go" {
		if sessionKey == "" {
			sessionKey = "yap:" + rand.Text()
		}
		opts = append(opts, sdk.WithHeaders(map[string]string{
			"User-Agent":         "yap",
			"x-opencode-session": sessionKey,
		}))
	}
	if len(provOpts) > 0 {
		opts = append(opts, sdk.WithProviderOptions(provOpts))
	}
	return opts
}
