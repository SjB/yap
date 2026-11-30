package utils

import (
	"os"
	"path/filepath"
	"strings"
)

// Path resolution and environment roots shared by the tools. Secret paths
// are deliberately NOT handled here: they belong to the secrets domain
// (secrets.go — IsSecretPath, SecretPathRule), which reuses ResolvePath and
// ExpandHome below as its mechanics.

// ResolvePath returns the absolute, cleaned path with symlinks resolved in
// the longest existing prefix. The non-existent tail (a file being created)
// is re-appended, so a symlink in an existing ancestor still resolves. It
// falls back to the cleaned absolute path when nothing resolves.
func ResolvePath(p string) (string, error) {
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", err
	}
	abs = filepath.Clean(abs)

	prefix, tail := abs, []string(nil)
	for {
		resolved, err := filepath.EvalSymlinks(prefix)
		if err == nil {
			if len(tail) == 0 {
				return resolved, nil
			}
			return filepath.Join(append([]string{resolved}, tail...)...), nil
		}
		parent := filepath.Dir(prefix)
		if parent == prefix { // reached the root; nothing resolves
			return abs, nil
		}
		tail = append([]string{filepath.Base(prefix)}, tail...)
		prefix = parent
	}
}

// ExpandHome resolves a leading ~ or ~/ in a user-supplied path to the
// home directory, so `~/x.py` works in every path field. Only
// the bare ~ form is handled (tools never need other-user home lookup);
// anything else — including `~user/` — is returned unchanged. On a home-dir
// lookup failure the input is returned untouched and the tool's normal
// error path applies.
func ExpandHome(p string) string {
	h, err := os.UserHomeDir()
	if err != nil {
		return p
	}
	if p == "~" {
		return h
	}
	if strings.HasPrefix(p, "~/") {
		return filepath.Join(h, p[2:])
	}
	return p
}

// ConfigDir returns yap's config directory: $XDG_CONFIG_HOME/yap when
// XDG_CONFIG_HOME holds a non-empty absolute path, else ~/.config/yap. It is
// the one place the XDG rule lives — settings.json, the chatgpt.json
// credentials and the auth lock files all resolve through it. A relative
// $XDG_CONFIG_HOME is ignored, matching the XDG spec and the Lua side
// (harness.path): a bad value must never move yap's state into the project
// directory.
func ConfigDir() string {
	if xdg := os.Getenv("XDG_CONFIG_HOME"); xdg != "" && filepath.IsAbs(xdg) {
		return filepath.Join(xdg, "yap")
	}
	home, _ := os.UserHomeDir()
	if home == "" {
		home = os.Getenv("HOME")
	}
	return filepath.Join(home, ".config", "yap")
}

// ToolPath resolves a tool-supplied filesystem path the way a subprocess tool
// does: expands a leading ~ and resolves a relative path against the frontend
// cwd (the project), falling back to the process cwd when the frontend sent
// none (one-shot `yap send`). bash already gets this via cmd.Dir = frontend
// cwd; this is the same resolution for the in-process mutating tools
// (write/edit), so their "relative or absolute" schema field, the bash
// sandbox, and the writable-allowlist guard (safety.IsWritablePath) all agree
// on where a relative path lands after a :cd.
func ToolPath(p string) string {
	p = ScratchPath(ExpandHome(p))
	if p == "" || filepath.IsAbs(p) {
		return p
	}
	if cwd := FrontendCwd(); cwd != "" {
		return filepath.Join(cwd, p)
	}
	if cwd, err := os.Getwd(); err == nil {
		return filepath.Join(cwd, p)
	}
	return p
}

// frontendCwd is the frontend's working directory for the turn in progress.
// The backend process's own cwd is fixed when the buffer spawns it, so a
// `:cd` in Neovim is invisible here: without this the documented default for
// bash ("the Neovim cwd") would be stale.
var frontendCwd string

// SetFrontendCwd records the cwd the frontend sent with this turn.
func SetFrontendCwd(dir string) { frontendCwd = dir }

// FrontendCwd returns the cwd reported with this turn, or "" when the
// frontend sent none (a one-shot `yap send`). Callers then keep the process
// cwd (cmd.Dir unset), which is where they already are.
func FrontendCwd() string { return frontendCwd }

// sessionsRoot is the frontend's session-data root, recorded with this turn.
// The `sessions` tool scopes its list/search/read to it, so a session can
// reach other saved sessions without a hardcoded path.
var sessionsRoot string

// SetSessionsRoot records the sessions_dir the frontend sent with this turn.
func SetSessionsRoot(dir string) { sessionsRoot = dir }

// SessionsRoot returns the sessions_dir for the turn in progress, or "" when
// the frontend sent none (a one-shot `yap send`).
func SessionsRoot() string { return sessionsRoot }

// assetsBase is the directory transient tool files are created in: the
// frontend's per-session assets dir when it sent one, else the system temp dir.
var assetsBase string

// SetAssetsBase records the per-session assets dir the frontend sent this turn.
func SetAssetsBase(dir string) { assetsBase = dir }

// AssetsBase returns the directory for transient tool files (live-tail logs,
// inline scripts, header files), creating it when the frontend
// supplied one. Falls back to the system temp dir (which honors $TMPDIR) so
// a one-shot `yap send` behaves as before.
func AssetsBase() string {
	if assetsBase != "" {
		if err := os.MkdirAll(assetsBase, 0o700); err == nil {
			return assetsBase
		}
	}
	return os.TempDir()
}

// cacheBase is the session's regenerable scratch dir: build caches, fetched
// downloads, quick-inspection clones — everything big or re-derivable that
// must NOT sync. It is the non-synced counterpart to assetsBase (the durable
// counterpart) and lives under the XDG cache home, outside the synced sessions
// tree. Only the sandbox consumes it (it binds the dir writable so the agent's
// bash can use it); the write/edit allowlist deliberately excludes it, matching
// assetsBase's exclusion of the build caches. Empty means no session cache dir
// (a one-shot `yap send`), in which case the sandbox adds no bind.
var cacheBase string

// SetCacheBase records the per-session cache dir the frontend sent this turn.
func SetCacheBase(dir string) { cacheBase = dir }

// CacheBase returns the session cache dir, or "" when the frontend sent none.
// Unlike AssetsBase it does NOT fall back to the temp dir: the sandbox binds
// it writable, and binding the temp dir there would defeat the private-tmpfs
// isolation. It is not created here — the sandbox MkdirAlls it lazily.
func CacheBase() string {
	return cacheBase
}

// SessionTmp is the directory the sandbox binds over /tmp: the session cache
// dir's tmp/ subtree, so a command's temp files survive to the next call
// instead of vanishing with a per-call tmpfs. It sits in the cache dir (not
// the assets dir) so /tmp scratch never enters the synced tree. Returns ""
// for a one-shot `yap send`, which has no session cache dir to persist into
// and keeps the sandbox's private tmpfs.
func SessionTmp() string {
	if cacheBase == "" {
		return ""
	}
	d := filepath.Join(cacheBase, "tmp")
	_ = os.MkdirAll(d, 0o700)
	return d
}

// ScratchPath maps a sandbox temp path (/tmp itself and anything under it) to
// the session temp dir the sandbox binds there (see SessionTmp), so the
// in-process tools and a sandboxed bash call see one /tmp. bash runs inside
// the sandbox, where /tmp is SessionTmp(); read, write, edit, search and glob
// run in the backend process, whose /tmp is the host's. Without this mapping a
// file bash wrote to /tmp is invisible to read, and a write to /tmp lands
// where no later bash call can see it. Every other path is returned unchanged,
// as is every path in a one-shot `yap send` (no session temp dir).
func ScratchPath(p string) string {
	if p == "" {
		return p
	}
	tmp := SessionTmp()
	if tmp == "" {
		return p
	}
	switch {
	case p == "/tmp":
		return tmp
	case strings.HasPrefix(p, "/tmp/"):
		return filepath.Join(tmp, p[len("/tmp/"):])
	}
	return p
}

// ScratchBase returns the directory for regenerable files the backend itself
// writes (the live-tail logs in wire.RunStreamed), mirroring where the sandbox
// points /tmp (SessionTmp): the session cache dir when the frontend
// sent one (creating it), else the system temp dir for a one-shot `yap send`.
// Transient files must never land in the synced assets dir — that is the
// durable bucket, and everything regenerable belongs in the cache dir.
func ScratchBase() string {
	if cacheBase != "" {
		if err := os.MkdirAll(cacheBase, 0o700); err == nil {
			return cacheBase
		}
	}
	return os.TempDir()
}
