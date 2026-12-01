#!/usr/bin/env bash
# Fast Lua cases only. See tests/run.sh for setup and YAP_TEST_FILTER.
exec "$(dirname "$0")/run.sh" --fast "$@"
