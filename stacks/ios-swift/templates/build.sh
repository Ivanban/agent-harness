#!/bin/sh
# Builds the iOS app for the Simulator (and runs any Xcode Run Script build phases such as SwiftLint).
# Customize the project path and scheme for your app.
set -eu
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

SCHEME="${SCHEME:-MyApp}"
PROJECT="${PROJECT:-MyApp/MyApp.xcodeproj}"

xcodebuild -project "$PROJECT" -scheme "$SCHEME" \
    -destination 'generic/platform=iOS Simulator' -quiet build
echo "ok: build succeeded"
