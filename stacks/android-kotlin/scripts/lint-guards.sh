#!/bin/sh
# Delegates to compiled Swift `harness-android lint-guards`.
set -eu
HARNESS_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
exec "$HARNESS_DIR/bin/harness-android" lint-guards "$@"
