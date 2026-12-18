#!/bin/sh
# Runs every automated check: harness sync drift, context size, build (with linters), and tests.
# Usage: scripts/check.sh [--build-only]
# --build-only compiles the test target without running assertions (for tasks whose tests are deferred to a paired Tester task).
# Exits non-zero if sync, build, or tests fail. The context size check only warns.

set -u
build_only=0
case "${1:-}" in
    "") ;;
    --build-only) build_only=1 ;;
    *) echo "Usage: scripts/check.sh [--build-only]" >&2; exit 1 ;;
esac

HARNESS_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
REPO_ROOT="${HARNESS_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
cd "$REPO_ROOT" || exit 1
export HARNESS_PROJECT_ROOT="$REPO_ROOT"

status=0

echo "== Harness sync"
if python3 -I "$HARNESS_DIR/bin/sync.py" --check; then
    :
else
    status=1
fi
if [ -f "$HARNESS_DIR/bin/update.py" ]; then
    python3 -I "$HARNESS_DIR/bin/update.py" --check || true
fi

eval "$(python3 -I "$HARNESS_DIR/bin/harness-config.py" shell-env)" || {
    echo "FAILED: could not load harness.json" >&2
    exit 1
}

BASE_FILES="AGENTS.md CLAUDE.md"
TOKEN_BUDGET="${HARNESS_TOKEN_BUDGET:-4000}"

check_context() {
    label="$1"; shift
    chars=$(cat "$@" | wc -c | tr -d ' ')
    tokens=$((chars / 4))
    if [ "$tokens" -gt "$TOKEN_BUDGET" ]; then
        echo "warning: $label is about $tokens tokens (budget $TOKEN_BUDGET). Move content to docs/ or a skill."
    else
        echo "ok: $label is about $tokens of $TOKEN_BUDGET tokens"
    fi
}

echo "== Context size"
# Check base + stack rules + project rules together (mirrors what an Executor loads per session).
existing_rules=""
for f in $HARNESS_STACK_RULES $HARNESS_PROJECT_RULES; do
    [ -f "$f" ] && existing_rules="$existing_rules $f"
done
if [ -n "$existing_rules" ]; then
    # shellcheck disable=SC2086
    check_context "$BASE_FILES$existing_rules" $BASE_FILES $existing_rules
else
    check_context "$BASE_FILES" $BASE_FILES
fi

echo "== Build"
if scripts/build.sh; then echo "ok: build"; else echo "FAILED: build"; status=1; fi

if [ "$build_only" = 1 ]; then
    echo "== Tests (build-only)"
    if scripts/test.sh --build-only; then echo "ok: tests compiled"; else echo "FAILED: test build"; status=1; fi
else
    echo "== Tests"
    if scripts/test.sh; then echo "ok: tests"; else echo "FAILED: tests"; status=1; fi
fi

exit $status
