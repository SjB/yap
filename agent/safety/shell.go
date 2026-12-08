// The shell domain is the lens the bash guard rules use on a command line:
// instead of regexes over the raw text, a rule sees the commands that will
// actually run.
//
// Why a parser. Text rules match words in the wrong place. `git commit -m
// "… ssh and systemctl …"` and `rg -n "crontab -e" docs/` are not remote
// shells, but a `\bssh\b` pattern cannot tell; anchoring the pattern at
// command position helps and is still a guess (a quoted `|` reads as a
// separator). The syntax tree knows which word is the command, what its
// arguments are, whether stdin comes from a pipeline, and whether the command
// sits inside a substitution — so a rule states an intent, and quoting,
// comments and argument text stop being a source of both false positives and
// bypasses. `timeout 20 ssh host`, `cd /tmp && ssh host` and `sudo -n ssh
// host` are one command each, not three patterns to keep in sync.

package safety

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"mvdan.cc/sh/v3/expand"
	"mvdan.cc/sh/v3/syntax"
)

// ShellCmd is one simple command lifted out of a parsed shell program, in the
// shape a rule reasons about.
type ShellCmd struct {
	// Name is the command word: the file's base name with the wrappers in
	// shellWrappers stripped, so `timeout 20 /usr/bin/ssh host` arrives as
	// "ssh" with args ["host"].
	Name string
	// Args are the words after the command word: quoted text unquoted, `~`
	// and `$HOME` expanded, and anything unresolvable (`$x`, `$(…)`, a glob)
	// rendered as an opaque placeholder so it can never read as a real flag
	// or path.
	Args []string
	// Pipe reports that the command's stdin is a pipeline stage. That is what
	// makes a bare `sh` a remote-code sink instead of a script runner.
	Pipe bool
	// Subst reports that the command runs inside a command substitution
	// (`$(…)`, backticks, `<(…)`), so its output feeds another command.
	Subst bool
	// Priv reports that the command was reached through sudo/doas.
	Priv bool
	// Redirs are the redirections attached to the command (`cmd > out < in`),
	// in the order they appear. A target is the resolved form (see Resolved):
	// quoted text unquoted, `~` and environment variables expanded, anything
	// unresolvable left opaque. Here-documents and here-strings carry no
	// target — their content is inline, not a file the command opens.
	Redirs []Redirect
	// Resolved is Args with environment variables expanded against the process
	// environment. It is deliberately a second view: flag and subcommand rules
	// read Args, whose opaque placeholders can never read as a real flag,
	// while path rules read Resolved, where `$XDG_CONFIG_HOME` has become a
	// real directory. A word that cannot be resolved (a substitution, an unset
	// variable, a glob) keeps its Args placeholder.
	Resolved []string
}

// Redirect is one redirection attached to a command, in the shape a rule
// reasons about. It keeps the safety package free of the syntax types a rule
// would otherwise import.
type Redirect struct {
	// Op is the operator spelled as the shell writes it: ">", ">>", ">|", "<",
	// "<>", ">&", "<&", "<<", "<<-", "<<<", "&>", "&>>".
	Op string
	// Target is the redirection word in its resolved form (like Resolved):
	// quoted text unquoted, `~` and environment variables expanded, the rest
	// opaque. Empty for a here-document or here-string, whose content is
	// inline rather than a file the command opens.
	Target string
	// Fd is the descriptor being redirected ("2>" names "2"); empty for the
	// command's default descriptor.
	Fd string
	// Write reports whether the redirection opens its target for writing
	// (">", ">>", ">|", "&>", "&>>", ">&"). Read redirections ("<", "<&") are
	// false.
	Write bool
}

// Has reports whether one of the command's arguments is exactly one of names.
func (c ShellCmd) Has(names ...string) bool {
	return HasArg(c.Args, names...)
}

// Sub returns the command's subcommand: the first argument that is not a flag,
// with the arguments after it.
func (c ShellCmd) Sub() (string, []string) {
	return Sub(c.Args)
}

// ResolvedAt returns the resolved form of Args[i] (see Resolved), or "" when
// i is out of range. Path rules read a word through this view, so an argument
// that named an environment variable reaches them as a real path.
func (c ShellCmd) ResolvedAt(i int) string {
	if i < 0 || i >= len(c.Resolved) {
		return ""
	}
	return c.Resolved[i]
}

// HasArg reports whether args contains one of words, exactly. Rules ask about
// flags and subcommand words this way rather than by substring, so `-d` does
// not match `-data` and `push` does not match `--push-option`.
func HasArg(args []string, words ...string) bool {
	for _, a := range args {
		for _, w := range words {
			if a == w {
				return true
			}
		}
	}
	return false
}

// Sub returns the first word in args that is not a flag, with the words after
// it: the subcommand of git, npm, docker, systemctl. Global options that take a
// separate value (`git -C dir push`) are skipped, so the subcommand is not one
// `-C` away from silent.
func Sub(args []string) (string, []string) {
	for i := 0; i < len(args); i++ {
		switch a := args[i]; {
		case a == "-C", a == "-c", a == "--git-dir", a == "--work-tree",
			a == "--namespace", a == "--exec-path":
			i++
		case strings.HasPrefix(a, "-"):
		default:
			return a, args[i+1:]
		}
	}
	return "", nil
}

// Shell builds a guard rule over the parsed command line, for rules that need
// the whole program (a pipeline's shape, a command substitution, a wrapper).
// A command that does not parse trips no shell rule: bash would refuse to run
// it too, and the sandbox is unaffected either way.
func Shell(name string, match func(cmds []ShellCmd) bool) Rule {
	return Rule{Name: name, Shell: match}
}

// ShellAny is Shell for the common case: trip when any command in the program
// satisfies match. Wrappers are already stripped by ParseShell.
func ShellAny(name string, match func(c ShellCmd) bool) Rule {
	return Shell(name, func(cmds []ShellCmd) bool {
		for _, c := range cmds {
			if match(c) {
				return true
			}
		}
		return false
	})
}

// ParseShell parses a bash command line and returns every simple command it
// would run, at any depth, or ok=false when the program does not parse. The
// second return value is the caller's cue that nothing could be inspected.
func ParseShell(src string) (cmds []ShellCmd, ok bool) {
	file, err := syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(src), "")
	if err != nil {
		return nil, false
	}
	home, _ := os.UserHomeDir()
	walkStmts(file.Stmts, shellCtx{home: home}, &cmds)
	return cmds, true
}

// CanonicalShell renders a bash command line through the parser's printer, so
// an approval prompt or audit record shows one stable spelling regardless of
// how the model pasted it (a multi-line heredoc, odd quoting, extra
// whitespace). A line that does not parse is returned unchanged — bash would
// refuse to run it too. The canonical form is display only, never executed.
func CanonicalShell(src string) string {
	file, err := syntax.NewParser(syntax.Variant(syntax.LangBash)).Parse(strings.NewReader(src), "")
	if err != nil {
		return src
	}
	var b strings.Builder
	if err := syntax.NewPrinter().Print(&b, file); err != nil {
		return src
	}
	return strings.TrimRight(b.String(), "\n")
}

// shellCtx carries what the walk cannot get from the node: the home directory
// words expand against, and whether we are inside a pipe or a substitution.
type shellCtx struct {
	home  string
	pipe  bool
	subst bool
}

func walkStmts(stmts []*syntax.Stmt, ctx shellCtx, out *[]ShellCmd) {
	for _, st := range stmts {
		before := len(*out)
		if st.Cmd != nil {
			walkCmd(st.Cmd, ctx, out)
		}
		attachRedirs(st.Redirs, before, ctx, out)
	}
}

func walkCmd(cmd syntax.Command, ctx shellCtx, out *[]ShellCmd) {
	switch c := cmd.(type) {
	case *syntax.CallExpr:
		if sc, ok := callCmd(c, ctx, out); ok {
			*out = append(*out, sc)
		}
	case *syntax.BinaryCmd:
		walkStmts([]*syntax.Stmt{c.X}, ctx, out)
		right := ctx
		if c.Op == syntax.Pipe || c.Op == syntax.PipeAll {
			right.pipe = true
		}
		walkStmts([]*syntax.Stmt{c.Y}, right, out)
	case *syntax.Subshell:
		walkStmts(c.Stmts, ctx, out)
	case *syntax.Block:
		walkStmts(c.Stmts, ctx, out)
	case *syntax.IfClause:
		for ic := c; ic != nil; ic = ic.Else {
			walkStmts(ic.Cond, ctx, out)
			walkStmts(ic.Then, ctx, out)
		}
	case *syntax.WhileClause:
		walkStmts(c.Cond, ctx, out)
		walkStmts(c.Do, ctx, out)
	case *syntax.ForClause:
		walkStmts(c.Do, ctx, out)
	case *syntax.CaseClause:
		for _, item := range c.Items {
			walkStmts(item.Stmts, ctx, out)
		}
	case *syntax.DeclClause: // declare/local/export/readonly/typeset
		for _, a := range c.Args {
			if a.Value != nil {
				walkWord(a.Value, ctx, out)
			}
		}
	case *syntax.FuncDecl:
		if c.Body != nil {
			walkStmts([]*syntax.Stmt{c.Body}, ctx, out)
		}
	case *syntax.TimeClause:
		if c.Stmt != nil {
			walkStmts([]*syntax.Stmt{c.Stmt}, ctx, out)
		}
	case *syntax.CoprocClause:
		if c.Stmt != nil {
			walkStmts([]*syntax.Stmt{c.Stmt}, ctx, out)
		}
	}
}

// callCmd turns a simple command into a ShellCmd and walks the substitutions
// in its words: `X=$(curl …) cmd` and `cmd $(curl …)` run the fetch first.
func callCmd(c *syntax.CallExpr, ctx shellCtx, out *[]ShellCmd) (ShellCmd, bool) {
	for _, a := range c.Assigns {
		if a.Value != nil {
			walkWord(a.Value, ctx, out)
		}
	}
	for _, w := range c.Args {
		walkWord(w, ctx, out)
	}
	if len(c.Args) == 0 {
		return ShellCmd{}, false
	}
	words := make([]string, 0, len(c.Args))
	resolved := make([]string, 0, len(c.Args))
	for _, w := range c.Args {
		r := renderWord(w, ctx.home)
		words = append(words, r)
		resolved = append(resolved, resolveWord(w, r))
	}
	name, args, priv, off := unwrap(filepath.Base(words[0]), words[1:])
	// args == words[1+off:]; its resolved counterpart is resolved[1+off:].
	return ShellCmd{Name: name, Args: args, Resolved: resolved[1+off:], Pipe: ctx.pipe, Subst: ctx.subst, Priv: priv}, true
}

// attachRedirs attaches a statement's redirections to the command they apply
// to. A redirect trails its command (`cmd > out < in`), so it belongs to the
// last simple command the statement produced; a statement that is only
// redirections (`> file`) is itself the command that creates or truncates the
// file, represented by an empty name so write rules can still see it.
func attachRedirs(redirs []*syntax.Redirect, before int, ctx shellCtx, out *[]ShellCmd) {
	if len(redirs) == 0 {
		return
	}
	rendered := make([]Redirect, 0, len(redirs))
	for _, r := range redirs {
		rendered = append(rendered, renderRedirect(r, ctx.home))
	}
	if len(*out) == before {
		*out = append(*out, ShellCmd{Redirs: rendered})
		return
	}
	last := &(*out)[len(*out)-1]
	last.Redirs = append(last.Redirs, rendered...)
}

// renderRedirect turns a syntax redirection into the safety Redirect a rule
// reads, resolving the target the way Args are resolved (see resolveWord).
// Here-documents and here-strings are inline content, not a file, so their
// target stays empty.
func renderRedirect(r *syntax.Redirect, home string) Redirect {
	op, write := redirectOp(r.Op)
	out := Redirect{Op: op, Write: write}
	if r.N != nil {
		out.Fd = r.N.Value
	}
	switch r.Op {
	case syntax.Hdoc, syntax.DashHdoc, syntax.WordHdoc:
		return out
	}
	if r.Word != nil {
		out.Target = resolveWord(r.Word, renderWord(r.Word, home))
	}
	return out
}

// redirectOp maps a redirection operator to its spelled form and whether it
// opens a target for writing. Descriptor duplications (>&, <&) are write or
// read only when their target is a file; a rule decides that from the target
// (a bare digit is a descriptor, not a file).
func redirectOp(op syntax.RedirOperator) (string, bool) {
	switch op {
	case syntax.RdrOut, syntax.RdrClob:
		return ">", true
	case syntax.AppOut:
		return ">>", true
	case syntax.RdrAll, syntax.RdrAllClob:
		return "&>", true
	case syntax.AppAll, syntax.AppAllClob:
		return "&>>", true
	case syntax.DplOut:
		return ">&", true
	case syntax.RdrIn:
		return "<", false
	case syntax.DplIn:
		return "<&", false
	case syntax.RdrInOut:
		return "<>", true
	case syntax.Hdoc:
		return "<<", false
	case syntax.DashHdoc:
		return "<<-", false
	case syntax.WordHdoc:
		return "<<<", false
	}
	return op.String(), false
}

// shellWrappers are the commands that exist only to launch the next command in
// their argument list. Stripping them is what keeps the rules about the
// command that runs, not about its launcher: `nohup timeout 30 nice ssh host`
// is an ssh. The list is Claude Code's, plus bash's `builtin`.
var shellWrappers = map[string]bool{
	"sudo": true, "sudoedit": true, "doas": true, "env": true, "nohup": true,
	"nice": true, "time": true, "timeout": true, "command": true,
	"builtin": true, "stdbuf": true,
}

// unwrap strips wrappers and reports whether the command was elevated, plus
// how many leading words the wrappers consumed (so the caller can align the
// resolved word view with the stripped arguments). A wrapper with no inner
// command (`env` alone) is returned as itself.
func unwrap(name string, args []string) (string, []string, bool, int) {
	priv := false
	off := 0
	for shellWrappers[name] {
		if name == "sudo" || name == "sudoedit" || name == "doas" {
			priv = true
		}
		i := commandArg(args)
		if i < 0 {
			return name, args, priv, off
		}
		off += i + 1
		name, args = filepath.Base(args[i]), args[i+1:]
	}
	return name, args, priv, off
}

// wrapperValueFlags are wrapper options that take a separate value, so the
// value is not mistaken for the command: `sudo -u root ssh host`,
// `timeout -s KILL 5 ssh host`. The list is short on purpose — a flag whose
// value is a number (`nice -n 10`, `timeout -k 5`) is already skipped, and a
// letter that collides across wrappers (sudo -s = shell, timeout -s = signal)
// is kept only where skipping the value of the harmless form is free.
var wrapperValueFlags = map[string]bool{
	"-u": true, "-g": true, "-p": true, "-U": true, "-C": true, "-R": true,
	"-s": true,
}

// commandArg returns the index of the argument that names the command a wrapper
// will run: flags, their values, `NAME=value` assignments and bare numbers or
// durations (`timeout 30`) are skipped. -1 when there is none.
func commandArg(args []string) int {
	for i := 0; i < len(args); i++ {
		a := args[i]
		if wrapperValueFlags[a] {
			i++
			continue
		}
		if a == "" || strings.HasPrefix(a, "-") || strings.Contains(a, "=") || isQuantity(a) {
			continue
		}
		return i
	}
	return -1
}

// isQuantity reports whether s is a bare number or a duration: `30`, `20s`,
// `5m`, `1h`.
func isQuantity(s string) bool {
	digits := strings.TrimSuffix(strings.TrimSuffix(strings.TrimSuffix(s, "s"), "m"), "h")
	if digits == "" {
		return false
	}
	for _, r := range digits {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

// renderWord flattens a word to the text a rule inspects. Quoted text is
// unquoted, `~` and `$HOME` expand (so a secret path is one comparison, not a
// second regex), and anything that cannot be resolved statically becomes an
// opaque placeholder.
func renderWord(w *syntax.Word, home string) string {
	var b strings.Builder
	for _, part := range w.Parts {
		renderPart(part, home, &b)
	}
	return b.String()
}

// opaque markers: an unresolvable word can never be mistaken for a flag or a
// path, and can never contribute an argument a rule reads as meaningful.
const (
	opaqueArg   = "$…"
	opaqueSubst = "$(…)"
	opaqueOther = "…"
)

func renderPart(part syntax.WordPart, home string, b *strings.Builder) {
	switch p := part.(type) {
	case *syntax.Lit:
		b.WriteString(expandHomeLit(p.Value, home))
	case *syntax.SglQuoted:
		b.WriteString(p.Value)
	case *syntax.DblQuoted:
		for _, inner := range p.Parts {
			renderPart(inner, home, b)
		}
	case *syntax.ParamExp:
		if home != "" && p.Param != nil && p.Param.Value == "HOME" && p.Index == nil && p.Slice == nil && p.Repl == nil && p.Exp == nil {
			b.WriteString(home)
			return
		}
		b.WriteString(opaqueArg)
	case *syntax.CmdSubst, *syntax.ProcSubst:
		b.WriteString(opaqueSubst)
	default:
		b.WriteString(opaqueOther)
	}
}

// expandHomeLit expands a leading `~/` the way the shell would. Tilde
// expansion is the one expansion the parser leaves to the caller.
func expandHomeLit(v, home string) string {
	if home != "" && strings.HasPrefix(v, "~/") {
		return home + v[1:]
	}
	return v
}

// resolveWord is the resolved view of one word: environment variables expand
// against the process environment, so a path rule sees where $XDG_CONFIG_HOME
// points instead of an opaque placeholder. A word that cannot be fully
// resolved — a command or process substitution, an unset variable — keeps its
// opaque rendering, so it can never read as a real path.
func resolveWord(w *syntax.Word, opaque string) string {
	cfg := &expand.Config{
		Env:     expand.FuncEnviron(os.Getenv),
		NoUnset: true,
		// expand.Literal calls ProcSubst unconditionally (only CmdSubst has a
		// nil check), so leaving it nil panics on `<(…)` instead of returning
		// an error. Both substitutions are opaque here: a resolved view never
		// runs a command.
		ProcSubst: func(*syntax.ProcSubst) (string, error) {
			return "", fmt.Errorf("process substitution")
		},
	}
	got, err := expand.Literal(cfg, w)
	if err != nil {
		return opaque
	}
	return got
}

// walkWord recurses into the substitutions inside a word.
func walkWord(w *syntax.Word, ctx shellCtx, out *[]ShellCmd) {
	for _, part := range w.Parts {
		walkPart(part, ctx, out)
	}
}

func walkPart(part syntax.WordPart, ctx shellCtx, out *[]ShellCmd) {
	switch p := part.(type) {
	case *syntax.CmdSubst:
		inner := ctx
		inner.subst = true
		walkStmts(p.Stmts, inner, out)
	case *syntax.ProcSubst:
		inner := ctx
		inner.subst = true
		walkStmts(p.Stmts, inner, out)
	case *syntax.DblQuoted:
		for _, nested := range p.Parts {
			walkPart(nested, ctx, out)
		}
	}
}
