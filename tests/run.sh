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
YAP_CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/yap"
YAP_BIN="$YAP_CACHE/bin/yap"
mkdir -p "$(dirname "$YAP_BIN")"
CGO_ENABLED=0 go build -o "$YAP_BIN" ./agent
# The Lua tests resolve the binary through $YAP_BIN (tests/helpers.lua), so
# the build stays in the cache dir and the checkout is left clean.
export YAP_BIN
export PATH="$(dirname "$YAP_BIN"):$PATH"
# Headless Neovim falls back to ./nvim.log in the cwd when its default log
# dir is unavailable; keep its log in the cache dir instead of the checkout.
export NVIM_LOG_FILE="$YAP_CACHE/logs/nvim.log"
mkdir -p "$(dirname "$NVIM_LOG_FILE")"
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
