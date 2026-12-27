#!/bin/sh
# Delegates to compiled Swift `harness-web lint-guards`.
set -eu
HARNESS_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
exec "$HARNESS_DIR/bin/harness-web" lint-guards "$@"
