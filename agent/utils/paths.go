package utils

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Path resolution and environment roots shared by the tools. Secret paths
// are deliberately NOT handled here: they belong to the secrets domain
// (secrets.go — IsSecretPath, SecretPathRule), which reuses ResolvePath and
// ExpandHome below as its mechanics.

// ResolvePath returns an absolute path, following symlinks component by
// component before interpreting .., including links whose targets do not yet
// exist. Missing components are retained for files being created. Other lookup
// errors and symlink loops are returned to the caller.
func ResolvePath(p string) (string, error) {
	if !filepath.IsAbs(p) {
		cwd, err := os.Getwd()
		if err != nil {
			return "", err
		}
		p = cwd + string(filepath.Separator) + p
	}
	pending := strings.Split(p, string(filepath.Separator))
	resolved := string(filepath.Separator)
	links := 0
	for len(pending) > 0 {
		part := pending[0]
		pending = pending[1:]
		switch part {
		case "", ".":
			continue
		case "..":
			resolved = filepath.Dir(resolved)
			continue
		}
		next := filepath.Join(resolved, part)
		info, err := os.Lstat(next)
		if err != nil {
			if !os.IsNotExist(err) {
				return "", err
			}
			resolved = next
			continue
		}
		if info.Mode()&os.ModeSymlink == 0 {
			resolved = next
			continue
		}
		links++
		if links > 255 {
			return "", fmt.Errorf("too many symlinks resolving %q", p)
		}
		target, err := os.Readlink(next)
		if err != nil {
			return "", err
		}
		if filepath.IsAbs(target) {
			resolved = string(filepath.Separator)
		}
		pending = append(strings.Split(target, string(filepath.Separator)), pending...)
	}
	return resolved, nil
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
		return h + string(filepath.Separator) + p[2:]
	}
	return p
}

// ConfigDir returns yap's config directory: $XDG_CONFIG_HOME/yap when
// XDG_CONFIG_HOME holds a non-empty absolute path, else ~/.config/yap. It is
// the one place the XDG rule lives — settings.json, the chatgpt.json
// credentials and the auth lock files all resolve through it. A relative
// $XDG_CONFIG_HOME is ignored, matching the XDG spec and the Lua side
// (harness.path) — R-data-paths.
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
	p = ExpandHome(p)
	if p == "" || filepath.IsAbs(p) {
		return p
	}
	if cwd := FrontendCwd(); cwd != "" {
		return cwd + string(filepath.Separator) + p
	}
	if cwd, err := os.Getwd(); err == nil {
		return cwd + string(filepath.Separator) + p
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

// assetsBase holds retained attachments and useful session deliverables.
var assetsBase string

// SetAssetsBase records the per-session assets dir the frontend sent this turn.
func SetAssetsBase(dir string) { assetsBase = dir }

// AssetsBase returns the retained-assets directory, creating it on demand.
// With no session it falls back to the system temp directory.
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
// tree. The sandbox binds it writable, the write/edit allowlist includes it,
// and SessionTmp/ScratchBase live under it. Empty means no session cache dir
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

// SessionTmp returns the real session-cache tmp directory used as TMPDIR by
// child processes. It is mounted at the same absolute path inside the sandbox.
// A one-shot send has no session cache and keeps its inherited TMPDIR.
func SessionTmp() string {
	if cacheBase == "" {
		return ""
	}
	d := filepath.Join(cacheBase, "tmp")
	_ = os.MkdirAll(d, 0o700)
	return d
}

// ScratchBase returns the directory for regenerable files the backend itself
// writes (the live-tail logs in wire.RunStreamed): the session cache dir when the frontend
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
