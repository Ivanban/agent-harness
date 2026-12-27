#!/bin/sh
# Non-destructively initializes a new or existing project to use agent-harness.
# Delegates to the compiled Swift `harness init` CLI.
set -eu
HARNESS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
exec "$HARNESS_DIR/bin/harness" init --harness-dir "$HARNESS_DIR" "$@"
