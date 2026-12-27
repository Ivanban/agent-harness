#!/bin/sh
# Delegates to compiled Swift `harness-ios review-context`.
set -eu
HARNESS_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
exec "$HARNESS_DIR/bin/harness-ios" review-context "$@"
