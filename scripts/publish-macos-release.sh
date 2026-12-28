#!/bin/sh
# Builds macOS (arm64) release binaries locally from a git tag, merges them with
# the Linux + Windows assets in the draft GitHub Release created by CI, updates
# SHA256SUMS.txt across all platforms, and publishes the GitHub Release.
#
# Usage:
#   scripts/publish-macos-release.sh <tag> [--skip-tests] [--keep-draft]
#
# Example:
#   git tag v0.5.2 && git push origin v0.5.2
#   scripts/publish-macos-release.sh v0.5.2

set -eu

usage() {
    cat <<'EOF' >&2
Usage: scripts/publish-macos-release.sh <tag> [--skip-tests] [--keep-draft]

Options:
  <tag>          Release tag to build and publish (e.g. v0.5.2)
  --skip-tests   Skip running `swift test` before building release binaries
  --keep-draft   Upload macOS tarballs and SHA256SUMS.txt but leave release as draft
EOF
    exit 2
}

TAG=""
SKIP_TESTS=0
KEEP_DRAFT=0

while [ $# -gt 0 ]; do
    case "$1" in
        --skip-tests) SKIP_TESTS=1 ;;
        --keep-draft) KEEP_DRAFT=1 ;;
        -h|--help)    usage ;;
        -*)           echo "error: unknown option '$1'" >&2; usage ;;
        *)
            if [ -z "$TAG" ]; then
                TAG="$1"
            else
                echo "error: unexpected argument '$1'" >&2
                usage
            fi
            ;;
    esac
    shift
done

[ -n "$TAG" ] || usage

case "$TAG" in
    v*) ;;
    *)
        echo "error: tag '$TAG' must start with 'v' (e.g. v0.5.2)" >&2
        exit 1
        ;;
esac

OS_RAW="$(uname -s)"
ARCH_RAW="$(uname -m)"
if [ "$OS_RAW" != "Darwin" ] || [ "$ARCH_RAW" != "arm64" ]; then
    echo "error: this script must run on an Apple Silicon Mac (Darwin arm64); detected $OS_RAW $ARCH_RAW" >&2
    exit 1
fi

for cmd in git swift gh shasum tar; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "error: required tool '$cmd' not found in PATH" >&2
        exit 1
    fi
done

if ! gh auth status >/dev/null 2>&1; then
    echo "error: GitHub CLI is not authenticated. Run: gh auth login" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if ! git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/${TAG}" >/dev/null 2>&1; then
    echo "error: git tag '${TAG}' does not exist locally. Create and push it first:" >&2
    echo "  git tag ${TAG} && git push origin ${TAG}" >&2
    exit 1
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/harness-release-${TAG}.XXXXXX")"
WORKTREE="$TMP_ROOT/src"
DIST_DIR="$TMP_ROOT/dist"
mkdir -p "$DIST_DIR"

cleanup() {
    git -C "$REPO_ROOT" worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

echo "== Checking out ${TAG} into isolated worktree"
git -C "$REPO_ROOT" worktree add --quiet --detach "$WORKTREE" "refs/tags/${TAG}"

if [ "$SKIP_TESTS" -eq 0 ]; then
    echo "== Running Swift tests on macOS (arm64)"
    swift build --package-path "$WORKTREE/cli" --product harness
    swift test --package-path "$WORKTREE/cli"
fi

echo "== Stamping HarnessVersion = ${TAG}"
cat > "$WORKTREE/cli/Sources/HarnessCore/Version.swift" <<EOF
import Foundation

public enum HarnessVersion {
    public static let current = "${TAG}"
}
EOF

echo "== Building release binaries (macos-arm64)"
for tool in harness harness-ios harness-web harness-android; do
    swift build --package-path "$WORKTREE/cli" -c release --arch arm64 --product "$tool"
done

BIN_DIR="$(swift build --package-path "$WORKTREE/cli" -c release --arch arm64 --show-bin-path)"
BUILT_VER="$("$BIN_DIR/harness" --version)"
echo "   harness --version -> ${BUILT_VER}"

echo "== Packaging macOS tarballs"
for tool in harness harness-ios harness-web harness-android; do
    tar -czf "$DIST_DIR/${tool}-macos-arm64.tar.gz" -C "$BIN_DIR" "$tool"
done

echo "== Checking GitHub Actions draft release for ${TAG}"
REPO_SLUG="$(gh repo view --json nameWithOwner -q .nameWithOwner)"
if ! gh release view "$TAG" --repo "$REPO_SLUG" >/dev/null 2>&1; then
    # See if the Release workflow for this tag is currently queued or running, and watch it finish.
    ACTIVE_RUN="$(gh run list \
        --repo "$REPO_SLUG" \
        --workflow release.yml \
        --limit 10 \
        --json databaseId,headBranch,status \
        --jq ".[] | select(.headBranch == \"${TAG}\" and (.status == \"queued\" or .status == \"in_progress\" or .status == \"waiting\")) | .databaseId" \
        | head -n 1 || true)"

    if [ -n "$ACTIVE_RUN" ]; then
        echo "   Waiting for GitHub Actions run #${ACTIVE_RUN} (Linux + Windows) to create draft release..."
        gh run watch "$ACTIVE_RUN" --repo "$REPO_SLUG" --exit-status
    fi
fi

if ! gh release view "$TAG" --repo "$REPO_SLUG" >/dev/null 2>&1; then
    echo "error: no GitHub Release (draft or published) found for '${TAG}' in ${REPO_SLUG}." >&2
    echo "Push the tag first so GitHub Actions builds Linux + Windows into a draft release:" >&2
    echo "  git push origin ${TAG}" >&2
    exit 1
fi

echo "== Downloading Linux + Windows assets from draft release ${TAG}"
gh release download "$TAG" \
    --repo "$REPO_SLUG" \
    --pattern '*-linux-*.tar.gz' \
    --pattern '*-windows-*.zip' \
    --dir "$DIST_DIR"

LINUX_COUNT="$(find "$DIST_DIR" -maxdepth 1 -name '*-linux-*.tar.gz' | wc -l | tr -d ' ')"
WIN_COUNT="$(find "$DIST_DIR" -maxdepth 1 -name '*-windows-*.zip' | wc -l | tr -d ' ')"
if [ "$LINUX_COUNT" -lt 6 ] || [ "$WIN_COUNT" -lt 3 ]; then
    echo "error: expected 6 Linux tarballs and 3 Windows zips in draft release ${TAG}, found ${LINUX_COUNT} Linux and ${WIN_COUNT} Windows." >&2
    echo "Check GitHub Actions status: gh run list --repo ${REPO_SLUG} --workflow release.yml" >&2
    exit 1
fi

echo "== Generating unified SHA256SUMS.txt"
(
    cd "$DIST_DIR"
    shasum -a 256 *.tar.gz *.zip | LC_ALL=C sort > SHA256SUMS.txt
)
cat "$DIST_DIR/SHA256SUMS.txt"

echo "== Uploading macOS tarballs and updated SHA256SUMS.txt to ${TAG}"
gh release upload "$TAG" \
    "$DIST_DIR/harness-macos-arm64.tar.gz" \
    "$DIST_DIR/harness-ios-macos-arm64.tar.gz" \
    "$DIST_DIR/harness-web-macos-arm64.tar.gz" \
    "$DIST_DIR/harness-android-macos-arm64.tar.gz" \
    "$DIST_DIR/SHA256SUMS.txt" \
    --repo "$REPO_SLUG" \
    --clobber

if [ "$KEEP_DRAFT" -eq 0 ]; then
    echo "== Publishing release ${TAG}"
    gh release edit "$TAG" --repo "$REPO_SLUG" --draft=false
fi

RELEASE_URL="$(gh release view "$TAG" --repo "$REPO_SLUG" --json url -q .url)"
echo ""
echo "Done: ${RELEASE_URL}"
