#!/bin/sh
# Runs Compose UI tests:
#   - Default (UI_TEST_MODE=robolectric): fast JVM Compose UI tests via Robolectric.
#   - Optional (UI_TEST_MODE=instrumented or --instrumented): connected Android device/emulator tests.
#
# Usage:
#   scripts/ui-test.sh [--only <Suite>] [--instrumented]
#
# Customize env vars for your project's naming convention:
#   UI_TEST_MODE                robolectric (default) | instrumented
#   GRADLE_UI_TEST_TASK         testDebugUnitTest (Robolectric mode)
#   UI_TEST_FILTER              *UiTest* (default class filter when --only is omitted in Robolectric mode)
#   GRADLE_INSTRUMENTED_TASK    connectedDebugAndroidTest (instrumented mode)
#   UI_TEST_RUNNER_PACKAGE      optional package prefix when --only passes a short class name in instrumented mode
set -eu
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

if [ ! -x ./gradlew ]; then
    echo "error: ./gradlew not found or not executable at $REPO_ROOT" >&2
    exit 1
fi

MODE="${UI_TEST_MODE:-robolectric}"
SUITE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --only)
            SUITE="${2:?Missing value for --only}"
            shift 2
            ;;
        --instrumented)
            MODE="instrumented"
            shift
            ;;
        *)
            echo "Usage: scripts/ui-test.sh [--only <Suite>] [--instrumented]" >&2
            exit 1
            ;;
    esac
done

JAVA_VER="$(java -version 2>&1 | head -1 || echo unknown)"

if [ "$MODE" = "instrumented" ]; then
    if ! command -v adb >/dev/null 2>&1; then
        echo "error: adb not found in PATH (required for instrumented UI tests)" >&2
        exit 1
    fi
    DEVICE="$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')"
    if [ -z "$DEVICE" ]; then
        echo "error: no online Android device or emulator found (run 'adb devices')" >&2
        exit 1
    fi
    MODEL="$(adb -s "$DEVICE" shell getprop ro.product.model 2>/dev/null | tr -d '\r' || echo unknown)"
    API="$(adb -s "$DEVICE" shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r' || echo unknown)"
    TASK="${GRADLE_INSTRUMENTED_TASK:-connectedDebugAndroidTest}"
    echo "Running instrumented UI tests ($TASK) on $MODEL (API $API, $DEVICE; $JAVA_VER)"
    if [ -n "$SUITE" ]; then
        TARGET_CLASS="$SUITE"
        if [ -n "${UI_TEST_RUNNER_PACKAGE:-}" ] && [ "${SUITE#*.}" = "$SUITE" ]; then
            TARGET_CLASS="${UI_TEST_RUNNER_PACKAGE}.${SUITE}"
        fi
        # shellcheck disable=SC2086
        ./gradlew $TASK "-Pandroid.testInstrumentationRunnerArguments.class=$TARGET_CLASS" --console=plain
    else
        # shellcheck disable=SC2086
        ./gradlew $TASK --console=plain
    fi
else
    TASK="${GRADLE_UI_TEST_TASK:-testDebugUnitTest}"
    FILTER="${UI_TEST_FILTER:-*UiTest*}"
    if [ -n "$SUITE" ]; then
        FILTER="*$SUITE*"
    fi
    echo "Running Robolectric Compose UI tests ($TASK --tests $FILTER) on $JAVA_VER"
    # shellcheck disable=SC2086
    ./gradlew $TASK --tests "$FILTER" --console=plain
fi
