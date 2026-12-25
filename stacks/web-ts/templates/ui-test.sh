#!/bin/sh
# Runs Playwright E2E UI tests when configured.
# Exits 0 cleanly with an informational message if no Playwright config or E2E tests exist yet.
#
# Usage:
#   scripts/ui-test.sh [--build-only] [--only <Suite[,SuiteB]>] [--changed <base>]
#
# Optional env vars:
#   PLAYWRIGHT_CONFIG   Path to Playwright config (auto-detected if unset)
#   E2E_TEST_DIR        Directory containing Playwright specs (auto-detected if unset)
set -eu
export PATH="$HOME/.bun/bin:$PATH"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

build_only=0
ONLY_SUITES=""
CHANGED_BASE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --build-only)
            build_only=1
            shift
            ;;
        --only)
            ONLY_SUITES="${2:?Missing value for --only}"
            shift 2
            ;;
        --changed)
            CHANGED_BASE="${2:?Missing value for --changed}"
            shift 2
            ;;
        *)
            echo "Usage: scripts/ui-test.sh [--build-only] [--only <Suite[,SuiteB]>] [--changed <base>]" >&2
            exit 1
            ;;
    esac
done

find_playwright_config() {
    if [ -n "${PLAYWRIGHT_CONFIG:-}" ] && [ -f "$PLAYWRIGHT_CONFIG" ]; then
        printf '%s\n' "$PLAYWRIGHT_CONFIG"
        return 0
    fi
    for cfg in playwright.config.ts playwright.config.mts playwright.config.js playwright.config.mjs; do
        if [ -f "$cfg" ]; then
            printf '%s\n' "$cfg"
            return 0
        fi
    done
    return 1
}

has_e2e_tests() {
    search_root="."
    if [ -n "${E2E_TEST_DIR:-}" ]; then
        [ -d "$E2E_TEST_DIR" ] || return 1
        search_root="$E2E_TEST_DIR"
    fi
    found=$(find "$search_root" \
        \( -name 'node_modules' -o -name '.next' -o -name '.harness' -o -name '.git' \) -prune -o \
        -type f \( -name '*.spec.ts' -o -name '*.spec.tsx' -o -name '*.e2e.ts' -o -name '*.e2e.tsx' \) \
        -print 2>/dev/null | head -n 1 || true)
    [ -n "$found" ]
}

PW_CONFIG="$(find_playwright_config || true)"
if [ -z "$PW_CONFIG" ]; then
    echo "Skipping UI tests: no Playwright config found (add playwright.config.ts to enable E2E tests)."
    exit 0
fi

if ! has_e2e_tests; then
    echo "Skipping UI tests: no Playwright E2E test files found."
    exit 0
fi

if ! command -v bun >/dev/null 2>&1; then
    echo "error: bun not found in PATH (expected in \$HOME/.bun/bin or system PATH)" >&2
    exit 1
fi

if [ "$build_only" = 1 ]; then
    echo "Typechecking Playwright UI tests (bun run typecheck)"
    bun run typecheck
    exit 0
fi

if [ -n "$CHANGED_BASE" ]; then
    changed_files=$(
        {
            git diff --name-only "$CHANGED_BASE"...HEAD 2>/dev/null || git diff --name-only "$CHANGED_BASE" 2>/dev/null || true
            git diff --name-only 2>/dev/null || true
        } | sort -u
    )
    ui_hit=0
    if [ -n "$changed_files" ]; then
        OLD_IFS="$IFS"
        IFS='
'
        set -f
        for f in $changed_files; do
            case "$f" in
                src/app/*|src/components/*|src/styles/*|public/*|e2e/*|tests/*|playwright/*|playwright.config.*|next.config.*|package.json|*.css|*.tsx|*.jsx|*.html|*.svg)
                    ui_hit=1
                    break
                    ;;
            esac
        done
        set +f
        IFS="$OLD_IFS"
    fi
    if [ "$ui_hit" = 0 ]; then
        echo "Skipping UI tests: no UI-impacting changes since $CHANGED_BASE."
        exit 0
    fi
fi

if [ -n "$ONLY_SUITES" ]; then
    echo "Running Playwright UI tests (--only $ONLY_SUITES)"
    OLD_IFS="$IFS"
    IFS=','
    set -f
    set --
    for suite in $ONLY_SUITES; do
        [ -n "$suite" ] && set -- "$@" "$suite"
    done
    set +f
    IFS="$OLD_IFS"
    bun x playwright test "$@"
else
    echo "Running Playwright UI tests"
    bun x playwright test
fi
