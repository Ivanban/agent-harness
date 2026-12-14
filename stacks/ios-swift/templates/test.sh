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

available() {
    xcrun simctl list devices available |
        awk -v want="-- iOS $IOS_VERSION" '/^-- / { on = (index($0, want) == 1); next } on' |
        sed -n 's/^ *\(iPhone[^(]*[^ (]\) *(.*/\1/p'
}

if available | grep -qx "$PREFERRED"; then
    DEVICE="$PREFERRED"
else
    DEVICE="$(available | head -n 1)"
    if [ -z "$DEVICE" ]; then
        echo "error: no iPhone simulator with iOS $IOS_VERSION is installed" >&2
        exit 1
    fi
    echo "note: $PREFERRED is not installed, using $DEVICE"
fi

action="test"
case "${1:-}" in
    "") ;;
    --build-only) action="build-for-testing" ;;
    *) echo "Usage: scripts/test.sh [--build-only]" >&2; exit 1 ;;
esac

echo "Testing ($action) on $DEVICE"
cd "$REPO_ROOT/$PACKAGE_DIR"
xcodebuild "$action" -scheme "$SCHEME" \
    -destination "platform=iOS Simulator,name=$DEVICE,OS=latest" -quiet
