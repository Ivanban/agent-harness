#!/bin/sh
# Runs offline unit tests via Bun (or typechecks tests only with --build-only).
# Usage: scripts/test.sh [--build-only]
set -eu
export PATH="$HOME/.bun/bin:$PATH"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

if ! command -v bun >/dev/null 2>&1; then
    echo "error: bun not found in PATH (expected in \$HOME/.bun/bin or system PATH)" >&2
    exit 1
fi

build_only=0
case "${1:-}" in
    "") ;;
    --build-only) build_only=1 ;;
    *) echo "Usage: scripts/test.sh [--build-only]" >&2; exit 1 ;;
esac

BUN_VER="$(bun --version 2>/dev/null || echo unknown)"

if [ "$build_only" = 1 ]; then
    echo "Typechecking tests (bun run typecheck) on bun $BUN_VER"
    bun run typecheck
else
    echo "Running unit tests (bun test) on bun $BUN_VER"
    bun test
fi
