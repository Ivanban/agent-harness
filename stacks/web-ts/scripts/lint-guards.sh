#!/bin/sh
# Reusable TypeScript web static-check guards beyond tsc and ESLint:
# - bans eslint-disable, @ts-ignore, and @ts-nocheck in production src/ code
# - bans dangerouslySetInnerHTML in production src/ code (XSS guard)
# - bans console.log( in src/app/ and src/components/ (allows CLI scripts like src/ingest/)
# - bans direct non-NEXT_PUBLIC_ process.env. reads in src/components/
#
# Environment variables (optional):
#   HARNESS_PROJECT_ROOT  Repo root (auto-detected if unset)
#   LINT_SOURCE_DIRS      Space-separated directories to scan (default: src)

set -eu

REPO_ROOT="${HARNESS_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
cd "$REPO_ROOT" || exit 1

status=0

collect_dirs() {
    if [ -n "${LINT_SOURCE_DIRS:-}" ]; then
        for d in $LINT_SOURCE_DIRS; do
            [ -d "$d" ] && printf '%s\n' "${d#./}"
        done
    elif [ -d src ]; then
        printf '%s\n' "src"
    fi
}

DIRS="$(collect_dirs)"
if [ -z "$DIRS" ]; then
    exit 0
fi

collect_files() {
    OLD_IFS="$IFS"
    IFS='
'
    set -f
    for dir in $DIRS; do
        find "$dir" \
            \( -name '__tests__' -o -name 'node_modules' -o -name '.next' \) -prune -o \
            -type f \( -name '*.ts' -o -name '*.tsx' \) \
            ! -name '*.test.ts' ! -name '*.test.tsx' \
            ! -name '*.spec.ts' ! -name '*.spec.tsx' \
            -print
    done | sed 's|^\./||' | sort
    set +f
    IFS="$OLD_IFS"
}

FILES="$(collect_files)"
if [ -z "$FILES" ]; then
    exit 0
fi

scan_file_pattern() {
    file="$1"
    pattern="$2"
    message="$3"
    hits=$(grep -nE "$pattern" "$file" 2>/dev/null || true)
    if [ -n "$hits" ]; then
        printf '%s\n' "$hits" | while IFS=: read -r line _; do
            echo "$REPO_ROOT/$file:$line: error: $message"
        done
        status=1
    fi
}

scan_non_public_env() {
    file="$1"
    lines=$(awk '
    {
        line = $0
        while (match(line, /process\.env\.[A-Za-z0-9_]*/)) {
            tok = substr(line, RSTART, RLENGTH)
            key = substr(tok, 13)
            if (key !~ /^NEXT_PUBLIC_/) {
                printf "%d\n", NR
                break
            }
            line = substr(line, RSTART + RLENGTH)
        }
    }
    ' "$file" 2>/dev/null || true)
    if [ -n "$lines" ]; then
        printf '%s\n' "$lines" | while IFS= read -r line; do
            [ -z "$line" ] && continue
            echo "$REPO_ROOT/$file:$line: error: Do not read non-NEXT_PUBLIC_ process.env values in src/components/; pass server data via props or API routes."
        done
        status=1
    fi
}

OLD_IFS="$IFS"
IFS='
'
set -f
for file in $FILES; do
    scan_file_pattern "$file" 'eslint-disable' 'Do not use eslint-disable in production code; fix the underlying lint violation instead.'
    scan_file_pattern "$file" '@ts-(ignore|nocheck)' 'Do not use @ts-ignore or @ts-nocheck in production code; fix the TypeScript error instead.'
    scan_file_pattern "$file" 'dangerouslySetInnerHTML' 'Do not use dangerouslySetInnerHTML in production code (XSS guard); render structured React elements instead.'
    case "$file" in
        src/app/*|*/src/app/*|src/components/*|*/src/components/*)
            scan_file_pattern "$file" 'console\.log\(' 'Do not leave console.log() in src/app/ or src/components/; remove debug logs.'
            ;;
    esac
    case "$file" in
        src/components/*|*/src/components/*)
            scan_non_public_env "$file"
            ;;
    esac
done
set +f
IFS="$OLD_IFS"

exit "$status"
