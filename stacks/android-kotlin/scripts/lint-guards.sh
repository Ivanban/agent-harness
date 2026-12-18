#!/bin/sh
# Reusable Android/Kotlin static-check guards beyond ktlint/detekt/Android Lint:
# - bans lint/compiler suppression escape hatches in production code (src/main)
# - bans GlobalScope usage in production code
#
# Environment variables (optional):
#   HARNESS_PROJECT_ROOT  Repo root (auto-detected if unset)
#   LINT_SOURCE_DIRS      Space-separated directories to scan (default: all */src/main)

set -eu

REPO_ROOT="${HARNESS_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
cd "$REPO_ROOT" || exit 1

status=0

collect_dirs() {
    if [ -n "${LINT_SOURCE_DIRS:-}" ]; then
        printf '%s\n' $LINT_SOURCE_DIRS
    else
        find . -maxdepth 4 -type d -path '*/src/main' \
            -not -path './.git/*' \
            -not -path './.gradle/*' \
            -not -path './.harness/*' \
            -not -path '*/build/*' | sed 's|^\./||' | sort
    fi
}

DIRS="$(collect_dirs)"
if [ -z "$DIRS" ]; then
    exit 0
fi

scan_pattern() {
    pattern="$1"
    message="$2"
    # shellcheck disable=SC2086
    hits=$(grep -rnE --include='*.kt' --include='*.kts' "$pattern" $DIRS 2>/dev/null || true)
    if [ -n "$hits" ]; then
        printf '%s\n' "$hits" | while IFS=: read -r file line _; do
            echo "$REPO_ROOT/$file:$line: error: $message"
        done
        status=1
    fi
}

scan_pattern 'ktlint-disable' 'Do not use ktlint-disable; fix the formatting violation instead.'
scan_pattern '@SuppressLint\s*\(' 'Do not use @SuppressLint in production code; fix the lint issue instead.'
scan_pattern '@Suppress\s*\(' 'Do not use @Suppress in production code; fix the underlying warning instead.'
scan_pattern '\bGlobalScope\b' 'Do not use GlobalScope; use structured concurrency with an injected scope.'

exit "$status"
