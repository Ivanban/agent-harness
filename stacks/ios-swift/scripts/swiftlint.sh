#!/bin/sh
# Reusable iOS SwiftLint runner:
# - runs SwiftLint (--strict) layering swiftlint-base.yml + project .swiftlint.yml
# - bans swiftlint:disable escape hatches
# - checks SwiftUI View bodies for heavy let preambles and inline closure bindings (SW11)
# - checks for redundant enclosing-type or Self prefixes on nested types (SW7)
# - checks SwiftUI View-first type ordering inside types and extensions (SW12)
# - verifies Swift Testing (no XCTest) in SWIFTLINT_TEST_DIRS
# - enforces 400-line limit on PREVIEW_SUPPORT_PATH (SW6)
#
# Environment variables (set by project scripts/swiftlint.sh):
#   HARNESS_PROJECT_ROOT   Repo root (auto-detected if unset)
#   SWIFTLINT_SOURCE_DIRS  Space-separated source directories to scan for swiftlint:disable
#   SWIFTLINT_TEST_DIRS    Space-separated test directories to scan for XCTest imports
#   PREVIEW_SUPPORT_PATH   Relative path to PreviewSupport.swift (optional)

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

STACK_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="${HARNESS_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
cd "$REPO_ROOT" || exit 1

BASE_CONFIG="$STACK_DIR/swiftlint-base.yml"
PROJECT_CONFIG="$REPO_ROOT/.swiftlint.yml"

status=0

if command -v swiftlint >/dev/null 2>&1; then
    if [ -f "$PROJECT_CONFIG" ]; then
        swiftlint lint --strict --quiet --config "$BASE_CONFIG" --config "$PROJECT_CONFIG" || status=1
    else
        swiftlint lint --strict --quiet --config "$BASE_CONFIG" || status=1
    fi
else
    echo "error: SwiftLint is not installed. Install it with 'brew install swiftlint'." >&2
    status=1
fi

# Disallow swiftlint:disable directives so agents cannot silence lint errors.
if [ -n "${SWIFTLINT_SOURCE_DIRS:-}" ]; then
    # shellcheck disable=SC2086
    disables=$(grep -rn --include='*.swift' 'swiftlint:disable' $SWIFTLINT_SOURCE_DIRS 2>/dev/null || true)
    if [ -n "$disables" ]; then
        printf '%s\n' "$disables" | while IFS=: read -r file line _; do
            echo "$REPO_ROOT/$file:$line:1: error: Do not use swiftlint:disable; fix the violation instead."
        done
        status=1
    fi
fi

# Keep SwiftUI View bodies thin (SW11), nested types unqualified inside their owner (SW7), and Views ordered first (SW12).
if [ -n "${SWIFTLINT_SOURCE_DIRS:-}" ]; then
    if command -v python3 >/dev/null 2>&1; then
        # shellcheck disable=SC2086
        python3 -I "$STACK_DIR/scripts/check-view-body.py" $SWIFTLINT_SOURCE_DIRS || status=1
        # shellcheck disable=SC2086
        python3 -I "$STACK_DIR/scripts/check-nested-qualification.py" $SWIFTLINT_SOURCE_DIRS || status=1
        # shellcheck disable=SC2086
        python3 -I "$STACK_DIR/scripts/check-view-type-order.py" $SWIFTLINT_SOURCE_DIRS || status=1
    else
        echo "error: python3 is required for check-view-body.py, check-nested-qualification.py, and check-view-type-order.py." >&2
        status=1
    fi
fi

# Unit tests use Swift Testing (import Testing), never XCTest.
if [ -n "${SWIFTLINT_TEST_DIRS:-}" ]; then
    # shellcheck disable=SC2086
    xctests=$(grep -rnE --include='*.swift' '^[[:space:]]*import[[:space:]]+XCTest\b' $SWIFTLINT_TEST_DIRS 2>/dev/null || true)
    if [ -n "$xctests" ]; then
        printf '%s\n' "$xctests" | while IFS=: read -r file line _; do
            echo "$REPO_ROOT/$file:$line:1: error: Use Swift Testing (import Testing) instead of XCTest."
        done
        status=1
    fi
fi

# Keep PreviewSupport.swift <= 400 lines (SW6).
if [ -n "${PREVIEW_SUPPORT_PATH:-}" ]; then
    preview_support="$REPO_ROOT/$PREVIEW_SUPPORT_PATH"
    if [ -f "$preview_support" ]; then
        lines=$(wc -l < "$preview_support" | tr -d ' ')
        if [ "$lines" -gt 400 ]; then
            echo "$preview_support:$lines:1: error: PreviewSupport.swift has $lines lines (limit 400); split into Debug/PreviewSupport+<Topic>.swift (SW6)."
            status=1
        fi
    fi
fi

exit "$status"
