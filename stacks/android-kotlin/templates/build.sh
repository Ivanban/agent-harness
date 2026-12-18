#!/bin/sh
# Builds the Android app and runs ktlint, detekt, Android Lint, and harness lint guards.
# Customize GRADLE_BUILD_TASKS if your project uses custom build flavors or task names.
set -eu
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

if [ ! -x ./gradlew ]; then
    echo "error: ./gradlew not found or not executable at $REPO_ROOT" >&2
    exit 1
fi

GRADLE_BUILD_TASKS="${GRADLE_BUILD_TASKS:-assembleDebug ktlintCheck detekt lintDebug}"

# shellcheck disable=SC2086
./gradlew $GRADLE_BUILD_TASKS --console=plain

if [ -x "$REPO_ROOT/.harness/stacks/android-kotlin/scripts/lint-guards.sh" ]; then
    HARNESS_PROJECT_ROOT="$REPO_ROOT" "$REPO_ROOT/.harness/stacks/android-kotlin/scripts/lint-guards.sh"
fi

echo "ok: build succeeded"
