package safety

import "regexp"

// The gate is a tool call's pre-execution approval check: the call either runs
// immediately or pauses the turn for an explicit Run/Deny. Rules are declared
// in the tool's source file (tools.Gate). See :help yap-guard-gate.

// Rule is one static approval rule for a tool call. Rules are declared in the
// tool's source file, in order; the first match supplies the reason shown in
// the approval notification, the audit log and the guard board.
type Rule struct {
	// Name is the short human label ("sudo", "remote content executed by
	// shell").
	Name string
	// Match reports whether the call's inspected text trips the rule.
	Match func(text string) bool
	// Shell reports whether the parsed command line trips the rule. Build it
	// with Shell or ShellAny instead of assigning directly. Only the tools
	// that run commands use it; a rule set with no Shell rule never parses.
	Shell func(cmds []ShellCmd) bool
}

// Pattern builds a rule that matches text against a regular expression. The
// expression is a compile-time constant: a bad one panics at init.
func Pattern(name, expr string) Rule {
	re := regexp.MustCompile(expr)
	return Rule{Name: name, Match: re.MatchString}
}

// MatchRules returns the name of the first rule matching text, or "" when the
// call may run (rules are ordered). The command line is parsed at most once
// per call, and only when a shell rule is reached.
func MatchRules(rules []Rule, text string) string {
	var cmds []ShellCmd
	parsed := false
	for _, r := range rules {
		switch {
		case r.Shell != nil:
			if !parsed {
				cmds, _ = ParseShell(text)
				parsed = true
			}
			if r.Shell(cmds) {
				return r.Name
			}
		case r.Match != nil && r.Match(text):
			return r.Name
		}
	}
	return ""
}
