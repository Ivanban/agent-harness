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

picked="$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys

want = tuple(int(p) for p in re.findall(r"\d+", sys.argv[1]))
preferred = sys.argv[2]
pinned_udid = sys.argv[3]
data = json.load(sys.stdin)

if pinned_udid:
    for key, devices in data.get("devices", {}).items():
        m = re.search(r"iOS[- ](\d+(?:[-.]\d+)*)$", key)
        ver_str = ".".join(re.split(r"[-.]", m.group(1))) if m else "unknown"
        for d in devices:
            if d.get("isAvailable", True) and d.get("udid") == pinned_udid:
                print("|".join((d["udid"], d["name"], ver_str)))
                sys.exit(0)
    sys.stderr.write(f"error: pinned SIMULATOR_UDID={pinned_udid} not found or unavailable\n")
    sys.exit(1)

runtimes = []
for key, devices in data.get("devices", {}).items():
    m = re.search(r"iOS[- ](\d+(?:[-.]\d+)*)$", key)
    if not m:
        continue
    ver = tuple(int(p) for p in re.split(r"[-.]", m.group(1)))
    if want and ver[:len(want)] != want:
        continue
    iphones = [
        d for d in devices
        if d.get("isAvailable", True) and d.get("name", "").startswith("iPhone")
    ]
    if iphones:
        runtimes.append((ver, ".".join(map(str, ver)), iphones))

if not runtimes:
    sys.exit(1)

runtimes.sort(key=lambda item: item[0], reverse=True)
_, ver_str, iphones = runtimes[0]
matches = [d for d in iphones if d["name"] == preferred] or iphones
chosen = next((d for d in matches if d.get("state") == "Booted"), matches[0])
print("|".join((chosen["udid"], chosen["name"], ver_str)))
' "$IOS_VERSION" "$PREFERRED" "$PINNED_UDID")" || {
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
