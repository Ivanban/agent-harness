#!/bin/sh
# Runs Swift package unit tests on an available iOS Simulator.
# Usage: scripts/test.sh [--build-only]
# Customize PACKAGE_DIR, SCHEME, PREFERRED, and IOS_VERSION for your app.
set -eu
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PACKAGE_DIR="${PACKAGE_DIR:-Packages/MyAppCore}"
SCHEME="${SCHEME:-MyAppCore}"
PREFERRED="${SIMULATOR:-iPhone 17 Pro}"
IOS_VERSION="${IOS_VERSION:-27}"
PINNED_UDID="${SIMULATOR_UDID:-}"

picked="$("$REPO_ROOT/.harness/bin/harness-ios" pick-simulator \
    --ios-version "$IOS_VERSION" \
    --preferred "$PREFERRED" \
    --pinned-udid "$PINNED_UDID")" || {
    echo "error: no iPhone simulator with iOS $IOS_VERSION is installed" >&2
    exit 1
}

IFS='|' read -r UDID DEVICE RUNTIME_VERSION <<EOF
$picked
EOF

if [ -z "$PINNED_UDID" ] && [ "$DEVICE" != "$PREFERRED" ]; then
    echo "note: $PREFERRED is not installed on iOS $RUNTIME_VERSION, using $DEVICE"
fi

action="test"
case "${1:-}" in
    "") ;;
    --build-only) action="build-for-testing" ;;
    *) echo "Usage: scripts/test.sh [--build-only]" >&2; exit 1 ;;
esac

echo "Testing ($action) on $DEVICE (iOS $RUNTIME_VERSION, $UDID)"
cd "$REPO_ROOT/$PACKAGE_DIR"
xcodebuild "$action" -scheme "$SCHEME" \
    -destination "platform=iOS Simulator,id=$UDID" -quiet
