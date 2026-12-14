#!/bin/sh
# Copies Xcode-bundled Apple agent skills into the project's .agents/skills/.
# Run after every Xcode update, review the diff, and commit it.
#
# Usage:
#   SKILLS="swiftui-specialist swiftui-whats-new-27" scripts/update-skills.sh [path/to/Xcode.app]

set -eu

SKILLS="${SKILLS:-swiftui-specialist}"
REPO_ROOT="${HARNESS_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"

if [ $# -gt 0 ]; then
    XCODE_APP="$1"
else
    XCODE_APP="$(xcode-select -p | sed 's|/Contents/Developer$||')"
fi
RESOURCES="$XCODE_APP/Contents/PlugIns/IDEIntelligenceChat.framework/Versions/A/Resources"

if [ ! -d "$RESOURCES" ]; then
    echo "error: no bundled skills at $RESOURCES" >&2
    exit 1
fi

PLIST="$XCODE_APP/Contents/version.plist"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$PLIST" 2>/dev/null \
    || python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["CFBundleShortVersionString"])' "$PLIST" 2>/dev/null \
    || echo unknown)"

for skill in $SKILLS; do
    template="$RESOURCES/$skill.idechatprompttemplate"
    if [ ! -f "$template" ]; then
        echo "error: $skill is not bundled in Xcode $VERSION" >&2
        exit 1
    fi
    dest="$REPO_ROOT/.agents/skills/$skill"
    rm -rf "$dest"
    mkdir -p "$dest/references"
    cp "$template" "$dest/SKILL.md"
    for ref in "$RESOURCES/$skill"-ref-*.md.packaged; do
        [ -f "$ref" ] || continue
        name="$(basename "$ref" .packaged)"
        cp "$ref" "$dest/references/${name#"$skill"-ref-}"
    done
done

echo "Xcode $VERSION" > "$REPO_ROOT/.agents/skills/XCODE_VERSION"
echo "Copied $SKILLS from Xcode $VERSION. Review with: git diff -- .agents/skills"
