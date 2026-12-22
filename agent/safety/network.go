package safety

import (
	"fmt"
	"net/netip"
	"strings"
	"unicode"
)

// NetworkGuardConfig lists domain suffixes and literal-address ranges that need approval.
type NetworkGuardConfig struct {
	AskDomains []string `json:"ask_domains"`
	AskCIDRs   []string `json:"ask_cidrs"`
}

// NetworkGuard matches textual destination mentions without resolving names.
// Its zero value matches nothing.
type NetworkGuard struct {
	domains  []string
	prefixes []netip.Prefix
}

func NewNetworkGuard(cfg NetworkGuardConfig) (*NetworkGuard, error) {
	g := &NetworkGuard{}
	for _, domain := range cfg.AskDomains {
		domain = strings.ToLower(strings.TrimSuffix(domain, "."))
		if !networkHostname(domain) {
			return nil, fmt.Errorf("invalid protected domain %q", domain)
		}
		g.domains = append(g.domains, domain)
	}
	for _, cidr := range cfg.AskCIDRs {
		prefix, err := netip.ParsePrefix(cidr)
		if err != nil {
			return nil, fmt.Errorf("invalid protected CIDR %q: %w", cidr, err)
		}
		if prefix.Addr().Is4In6() && prefix.Bits() >= 96 {
			prefix = netip.PrefixFrom(prefix.Addr().Unmap(), prefix.Bits()-96)
		}
		g.prefixes = append(g.prefixes, prefix.Masked())
	}
	return g, nil
}

// Match returns the first protected destination mentioned in text. This is a
// lexical tripwire, not a shell/URL parser or a network boundary: it also sees
// mentions in comments and paths, and does not expand variables, decode escaped
// or encoded names, interpret alternative IP spellings, or perform DNS lookups.
// Colons stay in tokens so IPv6 addresses cannot become hostname fragments;
// brackets, @, slashes, quotes and shell punctuation delimit tokens.
func (g *NetworkGuard) Match(text string) string {
	if g == nil || len(g.domains)+len(g.prefixes) == 0 {
		return ""
	}
	for _, token := range strings.FieldsFunc(text, func(r rune) bool {
		return !(unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_' || r == '-' || r == '.' || r == ':' || r == '%')
	}) {
		host := token
		if strings.Count(host, ":") == 1 {
			name, port, _ := strings.Cut(host, ":")
			if networkPort(port) {
				host = name
			}
		}
		if ip, err := netip.ParseAddr(host); err == nil {
			ip = ip.Unmap().WithZone("")
			for _, prefix := range g.prefixes {
				if prefix.Contains(ip) {
					return "mentions protected destination " + ip.String()
				}
			}
		}
		host = strings.ToLower(strings.TrimSuffix(host, "."))
		if !networkHostname(host) {
			continue
		}
		for _, domain := range g.domains {
			if host == domain || strings.HasSuffix(host, "."+domain) {
				return "mentions protected destination " + host
			}
		}
	}
	return ""
}

func networkPort(s string) bool {
	if s == "" {
		return false
	}
	for _, c := range s {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

func networkHostname(s string) bool {
	if len(s) == 0 || len(s) > 253 {
		return false
	}
	for _, label := range strings.Split(s, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return false
		}
		for _, c := range label {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
				return false
			}
		}
	}
	return true
}
