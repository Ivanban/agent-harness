#!/bin/sh
# Delegates to compiled Swift `harness-ios lint` (SwiftLint + SwiftSyntax SW7/SW11/SW12 + XCTest/SW6 guards).
set -eu
STACK_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HARNESS_DIR="$(cd "$STACK_DIR/../.." && pwd)"
exec "$HARNESS_DIR/bin/harness-ios" lint --stack-dir "$STACK_DIR" "$@"
