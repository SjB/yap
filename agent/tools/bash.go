package tools

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strings"
	"syscall"
	"time"

	"boers.email/yap/agent/safety"
	"boers.email/yap/agent/utils"
	"boers.email/yap/agent/wire"
)

type bashArgs struct {
	Command string `json:"command" jsonschema:"description=bash command to execute"`
	Timeout int    `json:"timeout,omitempty" jsonschema:"description=timeout in seconds (default 120)"`
	Cwd     string `json:"cwd,omitempty" jsonschema:"description=working directory (default: the Neovim cwd)"`
}

func init() {
	RegisterWithScript("bash",
		"Execute a bash command. Runs inside a bubblewrap sandbox (read-only filesystem; the project directory and session assets/cache are writable); a command that tries to write elsewhere is paused for approval. High-risk commands require user confirmation. Returns combined stdout/stderr and the exit code "+
			"(a non-zero exit is reported, not an error). Output is truncated to the LAST "+
			"2000 lines / 50KB; when truncated, the full output is saved to a file in the session cache dir (system temp for one-shot runs). "+
			"Non-interactive: stdin is /dev/null. Default timeout 120s. "+
			"Use the real session cache path or $TMPDIR for shared scratch; sandboxed /tmp is private to each call. "+
			"Runs in the Neovim working directory already — change it with `cwd`, never prefix `cd`. "+
			"To read files or list the project, prefer the `read`, `search`, or `glob` tools over `cat`/`ls`/`find`.",
		runBash, bashScriptType, runBashScript, runBashOutcome)
	Gate("bash", func(a *bashArgs) string { return a.Command }, bashRules...)
}

// bashRules are the bash tool's static guard rules. Shell rules fire on the
// parsed command line (safety.Shell), not on the raw text; the fork-bomb
// pattern matches the raw text. See :help yap-guard-gate.
var bashRules = append([]safety.Rule{
	// A raw network tool opening a listener or running a program on the far
	// side is the injected-payload shape, and the sandbox does not unshare the
	// network namespace, so it is invisible to the write barrier. This one is
	// ordered before the plain transfer rule so the reason names the payload.
	safety.ShellAny("network listener or shell", networkListener),

	// Remote content executed by the shell that receives it: a pipeline into a
	// shell with no script operand (`curl … | sh`), or a fetch inside a
	// command substitution.
	safety.Shell("remote content executed by shell", remoteContentPipe),
	safety.Shell("remote content command substitution", fetchInSubstitution),

	// Reaching another machine: file transfer and remote shells. A shell
	// command is the only way to drive ssh from the agent, so this rule is
	// where a remote shell is gated.
	safety.ShellAny("remote shell or file transfer", remoteTransfer),

	// Side effects on a remote: publishing changed history or an artifact is
	// the moment a mistake becomes public, and it is the highest-information
	// prompt on the list ("it shipped something").
	safety.ShellAny("publishes to a remote", publishesGit),
	safety.ShellAny("publishes to a registry", publishesRegistry),
	safety.ShellAny("merges or releases on a remote", ghMutates),

	// Local destruction the sandbox permits because it is inside the writable
	// allowlist: dropping uncommitted work.
	safety.ShellAny("irreversible git operation", rewritesGit),

	// Data leaving the machine: a fetch whose flags read a local file (an
	// `@file` upload, a cookie file, a client cert), and an environment dump.
	safety.ShellAny("reads a local file", curlReadsLocalFile),
	// A fetch whose flags write a file: gated only when the target is outside
	// the writable allowlist, mirroring the sandbox's write barrier (curl's own
	// EROFS message is "client returned ERROR on write", not the barrier's
	// phrase), so `curl -o ./file` into the project never prompts.
	safety.ShellAny("writes a local file outside the sandbox", curlWritesOutside),
	safety.ShellAny("pipes the environment out", dumpsEnvironment),

	// Machine state and privilege, neither of which is a filesystem write.
	safety.ShellAny("system power control", powerControl),
	safety.ShellAny("sudo", func(c safety.ShellCmd) bool { return c.Priv }),
	safety.Pattern("fork bomb", `:\(\)\s*\{`),
}, safety.SecretRevealRules()...)

// ─── rule predicates ───────────────────────────────────────────────────────

var (
	// A shell that reads its program from stdin is the sink half of a
	// `curl … | sh` pipe.
	shellPrograms = map[string]bool{"sh": true, "bash": true, "zsh": true, "dash": true, "ksh": true}
	// Commands that fetch a URL (the ones bash actually runs).
	fetchTools = map[string]bool{"curl": true, "wget": true}
	// Reaching another host. rsync is separate: it only counts when pointed at
	// a remote destination.
	remoteShells = map[string]bool{
		"ssh": true, "scp": true, "sftp": true, "telnet": true, "mosh": true,
		"nc": true, "ncat": true, "netcat": true, "socat": true,
	}
	// Package/artifact tools whose publish/push subcommand is irreversible.
	registryPublishers = map[string]bool{
		"npm": true, "pnpm": true, "yarn": true, "bun": true, "cargo": true,
		"gem": true, "poetry": true, "twine": true, "docker": true, "podman": true,
	}
)

// networkListener reports whether a raw network tool opens a listener or runs
// a command on the other end: `nc -l`, `ncat -e /bin/sh`, `socat TCP-LISTEN:1
// EXEC:sh`.
func networkListener(c safety.ShellCmd) bool {
	switch c.Name {
	case "nc", "ncat", "netcat", "socat":
	default:
		return false
	}
	for _, a := range c.Args {
		switch {
		case strings.HasPrefix(a, "EXEC:"), strings.HasPrefix(a, "SYSTEM:"):
			return true
		case strings.HasPrefix(a, "--listen"), strings.HasPrefix(a, "--exec"), strings.HasPrefix(a, "--sh-exec"):
			return true
		case strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && strings.ContainsAny(a, "lec"):
			return true
		}
	}
	return false
}

// remoteContentPipe reports whether a pipeline feeds a shell that reads its
// program from stdin: `curl evil | sh`, `wget -qO- x | sudo bash -s`.
func remoteContentPipe(cmds []safety.ShellCmd) bool {
	for _, c := range cmds {
		if c.Pipe && shellPrograms[c.Name] && runsStdinProgram(c) {
			return true
		}
	}
	return false
}

// runsStdinProgram reports whether a shell takes its program from stdin: it
// has no script operand, or was told `-s`/`-`. `-c` puts the program in argv,
// which is a different case.
func runsStdinProgram(c safety.ShellCmd) bool {
	if c.Has("-c") {
		return false
	}
	if c.Has("-s", "-") {
		return true
	}
	sub, _ := c.Sub()
	return sub == ""
}

// fetchInSubstitution reports whether a fetch runs inside a command
// substitution, whose output is then fed to something else:
// `echo $(curl -s https://x)`.
func fetchInSubstitution(cmds []safety.ShellCmd) bool {
	for _, c := range cmds {
		if c.Subst && fetchTools[c.Name] {
			return true
		}
	}
	return false
}

// remoteTransfer reports whether the command moves data to or runs a command
// on another host.
func remoteTransfer(c safety.ShellCmd) bool {
	if remoteShells[c.Name] {
		return true
	}
	if c.Name != "rsync" {
		return false
	}
	// rsync is remote only with a host:path destination or source; a local
	// rsync is routine.
	for _, a := range c.Args {
		if strings.HasPrefix(a, "-") {
			continue
		}
		if i := strings.Index(a, ":"); i > 0 && !strings.Contains(a[:i], "/") {
			return true
		}
	}
	return false
}

// publishesGit reports whether the command pushes commits or tags.
func publishesGit(c safety.ShellCmd) bool {
	if c.Name != "git" {
		return false
	}
	sub, _ := c.Sub()
	return sub == "push"
}

// publishesRegistry reports whether the command uploads a package, image or
// gem to a registry.
func publishesRegistry(c safety.ShellCmd) bool {
	if !registryPublishers[c.Name] {
		return false
	}
	sub, rest := c.Sub()
	switch sub {
	case "publish", "push", "upload":
		return true
	case "npm":
		// `yarn npm publish`: the subcommand is one level down.
		nested, _ := safety.Sub(rest)
		return nested == "publish"
	}
	return false
}

// ghMutates reports whether a gh invocation changes something on the remote
// (a merge, a release, a deleted repo) or issues a write API call.
func ghMutates(c safety.ShellCmd) bool {
	if c.Name != "gh" {
		return false
	}
	sub, rest := c.Sub()
	switch sub {
	case "pr", "mr", "release", "repo":
		nested, _ := safety.Sub(rest)
		return nested == "merge" || nested == "create" || nested == "delete" || nested == "close"
	case "api":
		return safety.HasArg(rest, "-X", "--method", "-f", "--field", "--raw-field")
	}
	return false
}

// rewritesGit reports whether the command discards committed or uncommitted
// work inside the project — the blast radius the sandbox permits, because the
// project directory is the one place the agent may write.
func rewritesGit(c safety.ShellCmd) bool {
	if c.Name != "git" {
		return false
	}
	sub, rest := c.Sub()
	switch sub {
	case "reset":
		return safety.HasArg(rest, "--hard")
	case "clean":
		// `-n`/`--dry-run` (also `-nf`, `-nd`) only reports what would be
		// removed; it deletes nothing, so it is not irreversible.
		for _, a := range rest {
			if a == "--dry-run" ||
				(strings.HasPrefix(a, "-") && !strings.HasPrefix(a, "--") && strings.ContainsRune(a, 'n')) {
				return false
			}
		}
		for _, a := range rest {
			if strings.HasPrefix(a, "-") && strings.Contains(a, "f") {
				return true
			}
		}
	}
	return false
}

// curlReadsLocalFile reports whether a bash curl/wget actually reads a local
// file: a file-valued option, or an `@file` body marker. Write-side options
// are a separate, target-aware rule (curlWritesOutside): a write into the
// project never prompts, and only a write outside the allowlist does.
func curlReadsLocalFile(c safety.ShellCmd) bool {
	return fetchTools[c.Name] && flagsReadLocalFiles(c.Args)
}

// curlWriteLong are the curl/wget long options whose value is a file or
// directory the command writes. A target outside the writable allowlist is
// gated pre-run — the sandbox refuses the write, but curl reports it as
// "client returned ERROR on write" (not "Read-only file system"), which the
// barrier's phrase-match does not recognize, so the gate gives a readable
// prompt instead of a silent failure. `-O`/`--remote-name` (curl) writes to
// cwd with no value and is never gated.
var curlWriteLong = []string{
	"--output", "--output-dir", "--dump-header", "--cookie-jar",
	"--output-document", // wget -O
}

// curlWritesOutside reports whether a curl/wget command writes a file to a
// location outside the writable allowlist (the project, the assets dir, the
// session cache dir, /tmp).
// It is the write-side counterpart to curlReadsLocalFile: reads are always
// gated (they can exfiltrate a secret), writes only when the target is not
// writable.
func curlWritesOutside(c safety.ShellCmd) bool {
	if !fetchTools[c.Name] {
		return false
	}
	for i := 0; i < len(c.Args); i++ {
		a := c.Args[i]
		var target string
		switch {
		case strings.HasPrefix(a, "--"):
			name, _, hasEq := strings.Cut(a, "=")
			if isCurlWriteFlag(name) {
				if hasEq {
					_, target, _ = strings.Cut(c.ResolvedAt(i), "=")
				} else if i+1 < len(c.Args) {
					target = c.ResolvedAt(i + 1)
					i++
				}
			}
		case len(a) == 2 && curlWriteShort(c.Name, a[1]):
			if i+1 < len(c.Args) {
				target = c.ResolvedAt(i + 1)
				i++
			}
		case len(a) > 2 && a[0] == '-' && a[1] != '-' && curlWriteShort(c.Name, a[1]):
			if r := c.ResolvedAt(i); len(r) > 2 {
				target = r[2:] // glued -oFILE
			}
		}
		if target == "" || target == "-" || target == "/dev/null" {
			continue // stdout/stderr, the discard sink, or no value given
		}
		if !safety.IsWritablePath(target) {
			return true
		}
	}
	return false
}

// curlWriteShort reports whether a single-letter flag takes a file value for
// the given tool: curl -o (output) -D (dump-header) -c (cookie-jar); wget
// -O (output-document). curl's -O is remote-name (no value) and never gated.
func curlWriteShort(tool string, c byte) bool {
	if tool == "wget" {
		return c == 'O'
	}
	return c == 'o' || c == 'D' || c == 'c'
}

// isCurlWriteFlag reports whether name is a curl/wget long output flag.
func isCurlWriteFlag(name string) bool {
	for _, f := range curlWriteLong {
		if name == f {
			return true
		}
	}
	return false
}

// curlReadFileLong are the curl options whose value is itself a local file
// (or directory): a file to upload, cookie material, TLS client material and
// credentials. They read a file even without the `@file` marker, so naming
// the flag is enough to gate.
var curlReadFileLong = []string{
	"--upload-file", "--netrc-file",
	"--cert", "--key", "--cacert", "--capath", "--crlfile", "--pubkey",
	"--proxy-cert", "--proxy-key", "--proxy-cacert", "--proxy-capath",
	"--proxy-crlfile",
}

// curlDataLong are the curl options whose value is inline data or an `@file`
// marker that reads a local file. They gate only on the marker, so a literal
// value (`--data-urlencode 'query=…'`) does not prompt.
var curlDataLong = []string{
	"--data", "--data-ascii", "--data-binary", "--data-urlencode",
	"--json", "--write-out",
}

// flagsReadLocalFiles reports whether the arguments of a curl/wget actually
// read a local file: a file-valued option, or the `@file` marker on a body
// option. It drives the "reads a local file" guard rule: the read itself is
// allowed, but the human must approve it because a prompt-injected curl could
// read a file — including a secret — and send it off the machine. A literal
// body value is not a read, so it does not gate.
func flagsReadLocalFiles(args []string) bool {
	for i := 0; i < len(args); i++ {
		f := args[i]
		if strings.HasPrefix(f, "--") {
			name, val, hasEq := strings.Cut(f, "=")
			if name == "--netrc" {
				return true // reads the credentials file
			}
			if hasEq {
				if curlReadLong(name, val) {
					return true
				}
				continue
			}
			if !curlReadLongFlag(name) {
				continue // boolean or unknown option: no value to inspect
			}
			if val, ok := takeValue(args, &i, ""); ok && curlReadLong(name, val) {
				return true
			}
			continue
		}
		if !strings.HasPrefix(f, "-") || f == "-" {
			continue // a bare value or stdin: not an option
		}
		// A short-flag cluster: only the last letter can carry a glued value
		// (`-d@file`); the earlier letters are standalone flags.
		letters := shortFlagLetters(f)
		if curlReadShort(letters, args, &i, f[len(letters)+1:]) {
			return true
		}
	}
	return false
}

// curlReadLongFlag reports whether name is a long option we inspect the value
// of for a local-file read.
func curlReadLongFlag(name string) bool {
	return name == "--cookie" || name == "--form" ||
		slices.Contains(curlReadFileLong, name) || slices.Contains(curlDataLong, name)
}

// curlReadLong reports whether a long option with the given value reads a
// local file.
func curlReadLong(name, val string) bool {
	switch {
	case slices.Contains(curlReadFileLong, name):
		return true
	case name == "--cookie":
		return isCookieFile(val)
	case name == "--form":
		return formReadsFile(val)
	case slices.Contains(curlDataLong, name):
		return dataReadsFile(name, val)
	}
	return false
}

// curlReadShort reports whether a short option reads a local file. letters is
// the option's letter run and glued is the text after it (`@file` in
// `-d@file`), empty when the value is the next argument.
func curlReadShort(letters string, args []string, i *int, glued string) bool {
	for j := 0; j < len(letters); j++ {
		c := letters[j]
		if c == 'n' {
			return true // -n/--netrc reads the credentials file
		}
		if j != len(letters)-1 {
			continue // only the last letter carries a glued value
		}
		switch c {
		case 'T', 'E':
			return true // --upload-file / --cert: the value is always a file
		case 'b':
			v, ok := takeValue(args, i, glued)
			return ok && isCookieFile(v)
		case 'F':
			v, ok := takeValue(args, i, glued)
			return ok && formReadsFile(v)
		case 'd':
			v, ok := takeValue(args, i, glued)
			return ok && dataReadsFile("--data", v)
		case 'w':
			v, ok := takeValue(args, i, glued)
			return ok && dataReadsFile("--write-out", v)
		}
	}
	return false
}

// takeValue returns the value of the option just seen: the glued text, or the
// next argument when the flag stands alone. It advances i past a consumed
// argument.
func takeValue(args []string, i *int, glued string) (string, bool) {
	if glued != "" {
		return glued, true
	}
	if *i+1 < len(args) {
		*i++
		return args[*i], true
	}
	return "", false
}

// isCookieFile reports whether a --cookie value names a file (as opposed to
// an inline name=value cookie): curl treats a value with no '=' as a file.
func isCookieFile(v string) bool {
	return v != "" && !strings.Contains(v, "=")
}

// formReadsFile reports whether a --form value reads a local file through its
// `@file` (content) or `<file` (multipart) markers. --form-string never reads
// a file, so it is not routed here.
func formReadsFile(v string) bool {
	_, content, ok := strings.Cut(v, "=")
	if !ok {
		return false
	}
	return strings.HasPrefix(content, "@") || strings.HasPrefix(content, "<")
}

// dataReadsFile reports whether a body option's value reads a local file: the
// `@file` marker. --data-urlencode also accepts a `name@file` form, so there
// an `@` without an `=` is a file too (`--data-urlencode 'query=…'` and
// `--data-urlencode 'email=user@example.com'` stay literal).
func dataReadsFile(flag, val string) bool {
	if strings.HasPrefix(val, "@") {
		return true
	}
	return flag == "--data-urlencode" && strings.Contains(val, "@") && !strings.Contains(val, "=")
}

// shortFlagLetters extracts the leading run of ASCII letters from a short
// option field, so a glued value (starting at `/`, `@`, `=`, a digit, …) is
// not scanned as further clustered flags: `-so/tmp/out` → "so".
func shortFlagLetters(f string) string {
	i := 1
	for i < len(f) {
		c := f[i]
		if c < 'A' || c > 'z' || (c > 'Z' && c < 'a') {
			break
		}
		i++
	}
	return f[1:i]
}

// dumpsEnvironment reports whether the command prints the whole environment
// (a stray provider key is the usual find), as opposed to setting a variable
// for one command, which unwrap treats as a wrapper. `printenv FOO` names one
// variable, so only a bare `printenv` (or `env`) is a dump.
func dumpsEnvironment(c safety.ShellCmd) bool {
	switch c.Name {
	case "env":
		return len(c.Args) == 0
	case "printenv":
		sub, _ := c.Sub()
		return sub == ""
	}
	return false
}

// powerControl reports whether the command powers off or reboots the machine.
func powerControl(c safety.ShellCmd) bool {
	switch c.Name {
	case "shutdown", "reboot", "halt", "poweroff":
		return true
	case "systemctl":
		return c.Has("poweroff", "reboot", "halt", "kexec", "suspend", "hibernate")
	case "init":
		return c.Has("0", "6")
	}
	return false
}

func runBash(a *bashArgs) (string, string, error) {
	return runBashOutcome(a, nil)
}

func runBashOutcome(a *bashArgs, outcome **wire.ToolOutcome) (string, string, error) {
	return executeBash(wire.TurnContext(), a, outcome, nil)
}

const bashScriptType = "{ output: string; truncated: boolean; full_output_path?: string; full_output_error?: string; exit_code: number; wall_time_seconds: number }"

func runBashScript(ctx context.Context, a *bashArgs) (string, json.RawMessage, error) {
	var result wire.StreamResult
	var outcome *wire.ToolOutcome
	text, _, err := executeBash(ctx, a, &outcome, &result)
	if err != nil {
		return text, nil, err
	}
	if outcome != nil && outcome.Outcome == "timeout" {
		return text, nil, fmt.Errorf("%s", text)
	}
	value, err := json.Marshal(result)
	return text, value, err
}

func executeBash(ctx context.Context, a *bashArgs, outcome **wire.ToolOutcome, result *wire.StreamResult) (string, string, error) {
	if strings.TrimSpace(a.Command) == "" {
		return "", "", fmt.Errorf("empty command")
	}
	// A command that matched a static guard rule was already approved by the
	// human before it ran, so it runs unsandboxed (R-compiled-tools).
	raw, _ := json.Marshal(a)
	preApproved := Match("bash", raw) != ""

	a.Cwd = utils.ExpandHome(a.Cwd)
	timeout := wire.ToolDefaultTimeout
	if a.Timeout > 0 {
		timeout = time.Duration(a.Timeout) * time.Second
	}

	// "default: the Neovim cwd" in the schema is a request-time value, not
	// this process's cwd (which is fixed at spawn and goes stale after :cd).
	if a.Cwd == "" {
		a.Cwd = utils.FrontendCwd()
	}
	if a.Cwd != "" {
		if st, err := os.Stat(a.Cwd); err != nil || !st.IsDir() {
			return "", "", fmt.Errorf("working directory does not exist: %s", a.Cwd)
		}
	}
	// projectDir is the sandbox's writable allowlist anchor: the frontend cwd
	// when set, else the backend's own cwd (a one-shot `yap send`).
	projectDir := utils.FrontendCwd()
	if projectDir == "" {
		projectDir, _ = os.Getwd()
	}

	buildCmd := func() *exec.Cmd {
		cmd := exec.Command("bash", "-c", a.Command)
		cmd.Env = safety.FilterEnvironment(os.Environ())
		if tmp := utils.SessionTmp(); tmp != "" {
			cmd.Env = append(cmd.Env, "TMPDIR="+tmp)
		}
		cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true} // own process group
		if a.Cwd != "" {
			cmd.Dir = a.Cwd
		}
		return cmd
	}

	if safety.SandboxActive() && !preApproved {
		text, err := runSandboxed(ctx, a.Command, projectDir, buildCmd, timeout, outcome, result)
		return text, "", err
	}

	text, _, err := wire.RunStreamedResult(ctx, "bash", a.Command, buildCmd(), timeout, outcome, result)
	if err != nil {
		return "", "", err
	}
	return text, "", nil
}

// runSandboxed runs the command inside the bubblewrap sandbox. When the write
// barrier blocks the command (EROFS), it asks the human — through the same
// Run/Deny approval the static guard rules use — whether to re-run the command
// unsandboxed; approval re-runs it, denial returns the sandboxed failure. A
// deny-read shadow is silent by design and never escalates.
func runSandboxed(ctx context.Context, command, projectDir string, buildCmd func() *exec.Cmd, timeout time.Duration, outcome **wire.ToolOutcome, result *wire.StreamResult) (string, error) {
	text, exit, err := wire.RunStreamedResult(ctx, "bash", command, safety.SandboxWrap(command, projectDir, buildCmd().Dir), timeout, outcome, result)
	if err != nil {
		return text, err // bwrap start failure (should not happen: SandboxActive() probed it)
	}
	if !safety.SandboxViolated(text, exit) {
		return text, nil
	}
	approved, aerr := wire.RequestApproval(safety.CanonicalShell(command), "bash", "bash hit read-only filesystem; rerun unsandboxed")
	if outcome != nil {
		*outcome = nil
	} // Approval failures already have guard badges.
	if aerr != nil {
		return text, aerr // no serve process (yap send), cancelled, or timed out
	}
	if !approved {
		return text + "\n[sandbox: write blocked by read-only filesystem; approval denied]", nil
	}
	text, _, err = wire.RunStreamedResult(ctx, "bash", command, buildCmd(), timeout, outcome, result)
	return text, err
}
