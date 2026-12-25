#!/bin/sh
# Runs TypeScript typechecking, ESLint, and harness web-ts lint guards.
set -eu
export PATH="$HOME/.bun/bin:$PATH"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

if ! command -v bun >/dev/null 2>&1; then
    echo "error: bun not found in PATH (expected in \$HOME/.bun/bin or system PATH)" >&2
    exit 1
fi

bun run typecheck
bun run lint

if [ -x "$REPO_ROOT/.harness/stacks/web-ts/scripts/lint-guards.sh" ]; then
    HARNESS_PROJECT_ROOT="$REPO_ROOT" "$REPO_ROOT/.harness/stacks/web-ts/scripts/lint-guards.sh"
fi

echo "ok: build succeeded"
