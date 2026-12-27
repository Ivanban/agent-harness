#!/bin/sh
# Delegates to compiled Swift `harness-ios update-skills`.
set -eu
HARNESS_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
exec "$HARNESS_DIR/bin/harness-ios" update-skills "$@"
