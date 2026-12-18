#!/bin/sh
# Runs JVM unit tests via Gradle.
# Usage: scripts/test.sh [--build-only]
# Customize GRADLE_UNIT_TEST_TASK / GRADLE_UNIT_TEST_BUILD_TASK if needed.
set -eu
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

if [ ! -x ./gradlew ]; then
    echo "error: ./gradlew not found or not executable at $REPO_ROOT" >&2
    exit 1
fi

GRADLE_UNIT_TEST_TASK="${GRADLE_UNIT_TEST_TASK:-testDebugUnitTest}"
GRADLE_UNIT_TEST_BUILD_TASK="${GRADLE_UNIT_TEST_BUILD_TASK:-compileDebugUnitTestKotlin}"

build_only=0
case "${1:-}" in
    "") ;;
    --build-only) build_only=1 ;;
    *) echo "Usage: scripts/test.sh [--build-only]" >&2; exit 1 ;;
esac

JAVA_VER="$(java -version 2>&1 | head -1 || echo unknown)"

if [ "$build_only" = 1 ]; then
    echo "Compiling unit tests ($GRADLE_UNIT_TEST_BUILD_TASK) on $JAVA_VER"
    # shellcheck disable=SC2086
    ./gradlew $GRADLE_UNIT_TEST_BUILD_TASK --console=plain
else
    echo "Running unit tests ($GRADLE_UNIT_TEST_TASK) on $JAVA_VER"
    # shellcheck disable=SC2086
    ./gradlew $GRADLE_UNIT_TEST_TASK --console=plain
fi
