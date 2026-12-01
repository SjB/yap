#!/usr/bin/env bash
# --fast runs only fast Lua cases. YAP_TEST_FILTER selects Lua cases by name.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export YAP_ROOT="$ROOT"

if [ "${1:-}" = --fast ]; then
  export YAP_TEST_TIER=fast
  shift
fi
if [ "$#" -ne 0 ]; then
  echo "usage: $0 [--fast]" >&2
  exit 2
fi

cd "$ROOT"
YAP_BIN="${XDG_CACHE_HOME:-$HOME/.cache}/yap/bin/yap"
mkdir -p "$(dirname "$YAP_BIN")"
CGO_ENABLED=0 go build -o "$YAP_BIN" ./agent
# The Lua tests invoke the agent as "$ROOT/yap" (a gitignored path). Point it
# at the freshly built binary so the suite is self-contained and does not
# depend on a pre-existing symlink in the checkout.
ln -sf "$YAP_BIN" "$ROOT/yap"
export PATH="$(dirname "$YAP_BIN"):$PATH"
if [ -z "${YAP_TEST_TIER:-}${YAP_TEST_FILTER:-}" ]; then
  CGO_ENABLED=0 go test ./...
  # The frontend attaches to a separate embedded Neovim over msgpack RPC.
  nvim --headless -u NONE -i NONE -n -l tests/yap_fold_ui.lua
fi

# mini.nvim is the test framework and is not vendored: use the checkout the
# devShell provides, or resolve one from nixpkgs.
if [ -z "${YAP_MINI_NVIM:-}" ]; then
  YAP_MINI_NVIM="$(nix build --impure --no-link --print-out-paths --expr '
    (builtins.getFlake "nixpkgs").legacyPackages.${builtins.currentSystem}.vimPlugins.mini-nvim
  ')" || exit 1
fi
export YAP_MINI_NVIM

exec nvim --headless -u NONE -i NONE -n -l tests/minitest.lua
