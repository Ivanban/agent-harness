#!/bin/sh
# Non-destructively initializes a new or existing project to use agent-harness.
#
# Usage (from project repo root):
#   /path/to/agent-harness/bin/init.sh [--stack <name|none>] [--name <ProjectName>] [--repo <url>] [--ref <ref>]
#
# Vendors .harness/ (if not already present) and scaffolds project files without
# overwriting existing harness.json, scripts/build.sh, scripts/test.sh,
# docs/*-rules.md, planning/QUESTIONS.md, or scripts/automation.env.

set -eu

HARNESS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_ROOT="$(pwd)"
STACK="none"
PROJECT_NAME="$(basename "$PROJECT_ROOT")"
HARNESS_REPO="https://github.com/Ivanban/agent-harness.git"
HARNESS_REF="main"

while [ $# -gt 0 ]; do
    case "$1" in
        --stack) STACK="${2:?Missing value for --stack}"; shift 2 ;;
        --name)  PROJECT_NAME="${2:?Missing value for --name}"; shift 2 ;;
        --repo)  HARNESS_REPO="${2:?Missing value for --repo}"; shift 2 ;;
        --ref)   HARNESS_REF="${2:?Missing value for --ref}"; shift 2 ;;
        -h|--help)
            sed -n '2,9p' "$0"
            exit 0 ;;
        *)
            echo "Unknown option: $1" >&2
            exit 1 ;;
    esac
done

if [ "$STACK" != "none" ] && [ ! -f "$HARNESS_DIR/stacks/$STACK/stack.json" ]; then
    echo "error: unknown stack '$STACK'. Available stacks:" >&2
    for d in "$HARNESS_DIR"/stacks/*/; do
        [ -f "${d}stack.json" ] && echo "  - $(basename "$d")" >&2
    done
    exit 1
fi

copy_if_missing() {
    src="$1"; dst="$2"; exec_flag="${3:-0}"
    if [ -e "$PROJECT_ROOT/$dst" ]; then
        echo "keep:   $dst (already exists)"
        return
    fi
    mkdir -p "$(dirname "$PROJECT_ROOT/$dst")"
    cp "$src" "$PROJECT_ROOT/$dst"
    [ "$exec_flag" = 1 ] && chmod +x "$PROJECT_ROOT/$dst"
    echo "create: $dst"
}

mkdir -p "$PROJECT_ROOT/docs/spec" "$PROJECT_ROOT/planning/tasks/pending" "$PROJECT_ROOT/planning/tasks/done" "$PROJECT_ROOT/planning/qa" "$PROJECT_ROOT/planning/reviews" "$PROJECT_ROOT/scripts"

# 1. harness.json
if [ -e "$PROJECT_ROOT/harness.json" ]; then
    echo "keep:   harness.json (already exists)"
elif [ "$STACK" != "none" ] && [ -f "$HARNESS_DIR/stacks/$STACK/templates/harness.json" ]; then
    sed "s/__PROJECT_NAME__/$PROJECT_NAME/g" "$HARNESS_DIR/stacks/$STACK/templates/harness.json" > "$PROJECT_ROOT/harness.json"
    python3 -I -c '
import json, sys
p, repo, ref = sys.argv[1], sys.argv[2], sys.argv[3]
data = json.loads(open(p, encoding="utf-8").read())
data.setdefault("harness", {})
data["harness"]["repo"] = repo
data["harness"]["ref"] = ref
open(p, "w", encoding="utf-8").write(json.dumps(data, indent=2) + "\n")
' "$PROJECT_ROOT/harness.json" "$HARNESS_REPO" "$HARNESS_REF"
    echo "create: harness.json (from stack '$STACK')"
else
    cat > "$PROJECT_ROOT/harness.json" <<EOF
{
  "schemaVersion": 1,
  "projectName": "$PROJECT_NAME",
  "harness": {
    "repo": "$HARNESS_REPO",
    "ref": "$HARNESS_REF"
  },
  "stacks": [],
  "projectRules": ["docs/project-rules.md"],
  "sourcePaths": ["src/**"],
  "testPaths": ["tests/**"],
  "protectedPaths": [],
  "askPaths": [],
  "deniedShellCommands": [],
  "skills": [],
  "qa": {
    "target": "your QA environment"
  }
}
EOF
    echo "create: harness.json"
fi

# 2. Core templates
copy_if_missing "$HARNESS_DIR/core/templates/QUESTIONS.md" "planning/QUESTIONS.md" 0
copy_if_missing "$HARNESS_DIR/core/templates/automation.env" "scripts/automation.env" 0

# 3. Project rules stub
RULES_PATH="docs/project-rules.md"
if [ "$STACK" != "none" ] && [ -f "$HARNESS_DIR/stacks/$STACK/stack.json" ]; then
    stack_rules_path=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("defaultProjectRules", ""))' "$HARNESS_DIR/stacks/$STACK/stack.json")
    [ -n "$stack_rules_path" ] && RULES_PATH="$stack_rules_path"
fi
if [ ! -e "$PROJECT_ROOT/$RULES_PATH" ]; then
    cat > "$PROJECT_ROOT/$RULES_PATH" <<EOF
# $PROJECT_NAME project rules

Project-specific stack rules, source layout, and conventions for $PROJECT_NAME. Read alongside \`AGENTS.md\` (and any active stack rules in \`.harness/stacks/\`) on every task. On a conflict with \`docs/spec/\`, the spec wins: log it in \`planning/QUESTIONS.md\`.

## Build and test

- \`scripts/build.sh\`: builds the project and runs static checks/linters.
- \`scripts/test.sh\`: runs unit tests (supports \`--build-only\` if your stack separates test compilation).

## Source layout

Document your directories and module boundaries here.
EOF
    echo "create: $RULES_PATH"
else
    echo "keep:   $RULES_PATH (already exists)"
fi

# 4. build.sh and test.sh
if [ "$STACK" != "none" ] && [ -f "$HARNESS_DIR/stacks/$STACK/templates/build.sh" ]; then
    copy_if_missing "$HARNESS_DIR/stacks/$STACK/templates/build.sh" "scripts/build.sh" 1
elif [ ! -e "$PROJECT_ROOT/scripts/build.sh" ]; then
    cat > "$PROJECT_ROOT/scripts/build.sh" <<'EOF'
#!/bin/sh
# Builds the project and runs linters/typechecks.
# Replace this stub with your project's build + lint commands.
set -eu
echo "error: configure scripts/build.sh for this project" >&2
exit 1
EOF
    chmod +x "$PROJECT_ROOT/scripts/build.sh"
    echo "create: scripts/build.sh (stub)"
else
    echo "keep:   scripts/build.sh (already exists)"
fi

if [ "$STACK" != "none" ] && [ -f "$HARNESS_DIR/stacks/$STACK/templates/test.sh" ]; then
    copy_if_missing "$HARNESS_DIR/stacks/$STACK/templates/test.sh" "scripts/test.sh" 1
elif [ ! -e "$PROJECT_ROOT/scripts/test.sh" ]; then
    cat > "$PROJECT_ROOT/scripts/test.sh" <<'EOF'
#!/bin/sh
# Runs unit tests. Supports optional --build-only flag for deferred-test tasks.
# Replace this stub with your project's test command.
set -eu
echo "error: configure scripts/test.sh for this project" >&2
exit 1
EOF
    chmod +x "$PROJECT_ROOT/scripts/test.sh"
    echo "create: scripts/test.sh (stub)"
else
    echo "keep:   scripts/test.sh (already exists)"
fi

if [ "$STACK" != "none" ] && [ -f "$HARNESS_DIR/stacks/$STACK/templates/ui-test.sh" ]; then
    copy_if_missing "$HARNESS_DIR/stacks/$STACK/templates/ui-test.sh" "scripts/ui-test.sh" 1
fi

# 5. Ensure .gitignore ignores planning/run/ and .claude/settings.local.json
touch "$PROJECT_ROOT/.gitignore"
for entry in ".claude/settings.local.json" "planning/run/"; do
    if ! grep -qxF "$entry" "$PROJECT_ROOT/.gitignore"; then
        printf '%s\n' "$entry" >> "$PROJECT_ROOT/.gitignore"
        echo "ignore: $entry"
    fi
done

# 6. Vendor .harness/ if not already present in the project
if [ ! -e "$PROJECT_ROOT/.harness" ] && [ ! -L "$PROJECT_ROOT/.harness" ]; then
    python3 -I "$HARNESS_DIR/bin/update.py" \
        --project "$PROJECT_ROOT" \
        --from "$HARNESS_DIR" \
        --repo "$HARNESS_REPO" \
        --ref "$HARNESS_REF" \
        --no-sync \
        --no-doctor
fi

# 7. Run sync.py from the project's .harness/
echo ""
HARNESS_PROJECT_ROOT="$PROJECT_ROOT" python3 -I "$PROJECT_ROOT/.harness/bin/sync.py"

echo ""
echo "Next steps:"
echo "  1. Edit harness.json (sourcePaths, testPaths, protectedPaths, deniedShellCommands, qa)."
echo "  2. Wire scripts/build.sh and scripts/test.sh to your project."
echo "  3. Add your project layout and conventions to $RULES_PATH."
if [ "$STACK" != "none" ] && [ -f "$PROJECT_ROOT/.harness/stacks/$STACK/SETUP.md" ]; then
    echo "  4. Follow .harness/stacks/$STACK/SETUP.md to install recommended MCPs, plugins, and skills."
fi
echo "  5. Run: scripts/update-harness.sh --status && python3 .harness/bin/doctor.py && scripts/check.sh"
