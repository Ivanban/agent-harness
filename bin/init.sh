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

FIRST_ADOPTION=0
if [ ! -e "$PROJECT_ROOT/.harness" ] && [ ! -L "$PROJECT_ROOT/.harness" ]; then
    FIRST_ADOPTION=1
fi

RULES_PATH="docs/project-rules.md"
if [ "$STACK" != "none" ] && [ -f "$HARNESS_DIR/stacks/$STACK/stack.json" ]; then
    stack_rules_path=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("defaultProjectRules", ""))' "$HARNESS_DIR/stacks/$STACK/stack.json")
    [ -n "$stack_rules_path" ] && RULES_PATH="$stack_rules_path"
fi

mkdir -p "$PROJECT_ROOT/docs/spec" "$PROJECT_ROOT/planning/tasks/pending" "$PROJECT_ROOT/planning/tasks/done" "$PROJECT_ROOT/planning/qa" "$PROJECT_ROOT/planning/reviews" "$PROJECT_ROOT/scripts"

# 1. harness.json (auto-registers any existing skills from .agents/skills/ and .claude/skills/)
if [ -e "$PROJECT_ROOT/harness.json" ]; then
    echo "keep:   harness.json (already exists)"
else
    if [ "$STACK" != "none" ] && [ -f "$HARNESS_DIR/stacks/$STACK/templates/harness.json" ]; then
        sed "s/__PROJECT_NAME__/$PROJECT_NAME/g" "$HARNESS_DIR/stacks/$STACK/templates/harness.json" > "$PROJECT_ROOT/harness.json"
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
  "projectRules": ["$RULES_PATH"],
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
    python3 -I -c '
import json, sys
from pathlib import Path

manifest_path = Path(sys.argv[1])
project_root = Path(sys.argv[2])
repo, ref, rules_path = sys.argv[3], sys.argv[4], sys.argv[5]

data = json.loads(manifest_path.read_text(encoding="utf-8"))
data.setdefault("harness", {})
data["harness"]["repo"] = repo
data["harness"]["ref"] = ref

rules = list(data.get("projectRules") or [])
if rules_path and rules_path not in rules:
    rules.append(rules_path)
data["projectRules"] = rules

discovered = set()
for rel_dir in (".agents/skills", ".claude/skills"):
    sdir = project_root / rel_dir
    if sdir.is_dir():
        for entry in sdir.iterdir():
            if entry.is_dir() and (entry / "SKILL.md").is_file():
                discovered.add(entry.name)

existing_skills = list(data.get("skills") or [])
added_skills = [s for s in sorted(discovered) if s not in existing_skills]
if added_skills:
    data["skills"] = existing_skills + added_skills

manifest_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
if added_skills:
    print("register: skills in harness.json (" + ", ".join(added_skills) + ")")
' "$PROJECT_ROOT/harness.json" "$PROJECT_ROOT" "$HARNESS_REPO" "$HARNESS_REF" "$RULES_PATH"
fi

# 2. Core templates
copy_if_missing "$HARNESS_DIR/core/templates/QUESTIONS.md" "planning/QUESTIONS.md" 0
copy_if_missing "$HARNESS_DIR/core/templates/automation.env" "scripts/automation.env" 0

# 3. Project rules (preserve any pre-existing AGENTS.md / CLAUDE.md before sync.py runs)
RULES_OUTPUT=$(python3 -I -c '
import json, shutil, sys
from pathlib import Path

project_root = Path(sys.argv[1])
harness_dir = Path(sys.argv[2])
project_name = sys.argv[3]
rules_path = sys.argv[4]

core_agents = (harness_dir / "core" / "AGENTS.md").read_text(encoding="utf-8")
core_claude = (harness_dir / "core" / "CLAUDE.md").read_text(encoding="utf-8")

agents_file = project_root / "AGENTS.md"
claude_file = project_root / "CLAUDE.md"

has_custom_agents = False
agents_content = ""
if agents_file.is_file():
    txt = agents_file.read_text(encoding="utf-8")
    if txt != core_agents and txt.strip():
        has_custom_agents = True
        agents_content = txt

has_custom_claude = False
claude_content = ""
if claude_file.is_file():
    same_as_agents = agents_file.is_file() and claude_file.resolve() == agents_file.resolve()
    if not same_as_agents:
        txt = claude_file.read_text(encoding="utf-8")
        if txt != core_claude and txt.strip() and txt.strip() != "@AGENTS.md":
            has_custom_claude = True
            claude_content = txt

rules_file = project_root / rules_path

def ensure_rules_in_manifest() -> None:
    manifest_path = project_root / "harness.json"
    if not manifest_path.is_file():
        return
    data = json.loads(manifest_path.read_text(encoding="utf-8"))
    rules = list(data.get("projectRules") or [])
    if rules_path not in rules:
        rules.append(rules_path)
        data["projectRules"] = rules
        manifest_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")

if not rules_file.exists():
    rules_file.parent.mkdir(parents=True, exist_ok=True)
    if has_custom_agents or has_custom_claude:
        header = (
            f"# {project_name} project rules\n\n"
            f"Project-specific stack rules, source layout, and conventions for {project_name}. "
            "Read alongside `AGENTS.md` (and any active stack rules in `.harness/stacks/`) on every task. "
            "On a conflict with `docs/spec/`, the spec wins: log it in `planning/QUESTIONS.md`.\n"
        )
        sections = [header]
        migrated_sources = []
        if has_custom_agents and has_custom_claude and agents_content.strip() == claude_content.strip():
            sections.append(f"## Migrated from AGENTS.md / CLAUDE.md\n\n{agents_content.strip()}\n")
            migrated_sources.extend(["AGENTS.md", "CLAUDE.md"])
        else:
            if has_custom_agents:
                sections.append(f"## Migrated from AGENTS.md\n\n{agents_content.strip()}\n")
                migrated_sources.append("AGENTS.md")
            if has_custom_claude:
                sections.append(f"## Migrated from CLAUDE.md\n\n{claude_content.strip()}\n")
                migrated_sources.append("CLAUDE.md")
        rules_file.write_text("\n---\n\n".join(sections), encoding="utf-8")
        for src in migrated_sources:
            print(f"migrate: {src} -> {rules_path}")
        ensure_rules_in_manifest()
    else:
        rules_file.write_text(
            f"# {project_name} project rules\n\n"
            f"Project-specific stack rules, source layout, and conventions for {project_name}. "
            "Read alongside `AGENTS.md` (and any active stack rules in `.harness/stacks/`) on every task. "
            "On a conflict with `docs/spec/`, the spec wins: log it in `planning/QUESTIONS.md`.\n\n"
            "## Build and test\n\n"
            "- `scripts/build.sh`: builds the project and runs static checks/linters.\n"
            "- `scripts/test.sh`: runs unit tests (supports `--build-only` if your stack separates test compilation).\n\n"
            "## Source layout\n\n"
            "Document your directories and module boundaries here.\n",
            encoding="utf-8",
        )
        print(f"create: {rules_path}")
else:
    print(f"keep:   {rules_path} (already exists)")
    if has_custom_agents:
        shutil.copy2(agents_file, project_root / "AGENTS.md.pre-harness.bak")
        print(f"backup: AGENTS.md -> AGENTS.md.pre-harness.bak ({rules_path} already exists)")
    if has_custom_claude:
        shutil.copy2(claude_file, project_root / "CLAUDE.md.pre-harness.bak")
        print(f"backup: CLAUDE.md -> CLAUDE.md.pre-harness.bak ({rules_path} already exists)")
    if has_custom_agents or has_custom_claude:
        ensure_rules_in_manifest()
' "$PROJECT_ROOT" "$HARNESS_DIR" "$PROJECT_NAME" "$RULES_PATH")
printf '%s\n' "$RULES_OUTPUT"

MIGRATED_INSTRUCTIONS=0
BACKED_UP_INSTRUCTIONS=""
case "$RULES_OUTPUT" in
    *"migrate: "*) MIGRATED_INSTRUCTIONS=1 ;;
esac
case "$RULES_OUTPUT" in
    *"backup: AGENTS.md -> AGENTS.md.pre-harness.bak"*)
        BACKED_UP_INSTRUCTIONS="$BACKED_UP_INSTRUCTIONS AGENTS.md.pre-harness.bak" ;;
esac
case "$RULES_OUTPUT" in
    *"backup: CLAUDE.md -> CLAUDE.md.pre-harness.bak"*)
        BACKED_UP_INSTRUCTIONS="$BACKED_UP_INSTRUCTIONS CLAUDE.md.pre-harness.bak" ;;
esac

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

# 6. Back up pre-existing agent configs on first-time adoption before sync.py runs
BACKED_UP_CONFIGS=""
if [ "$FIRST_ADOPTION" = 1 ]; then
    for cfg_rel in ".claude/settings.json" ".mcp.json" "opencode.json"; do
        if [ -f "$PROJECT_ROOT/$cfg_rel" ]; then
            bak_rel="${cfg_rel}.pre-harness.bak"
            cp "$PROJECT_ROOT/$cfg_rel" "$PROJECT_ROOT/$bak_rel"
            echo "backup: $cfg_rel -> $bak_rel"
            BACKED_UP_CONFIGS="$BACKED_UP_CONFIGS $bak_rel"
        fi
    done
fi

# 7. Vendor .harness/ if not already present in the project
if [ ! -e "$PROJECT_ROOT/.harness" ] && [ ! -L "$PROJECT_ROOT/.harness" ]; then
    python3 -I "$HARNESS_DIR/bin/update.py" \
        --project "$PROJECT_ROOT" \
        --from "$HARNESS_DIR" \
        --repo "$HARNESS_REPO" \
        --ref "$HARNESS_REF" \
        --no-sync \
        --no-doctor
fi

# 8. Run sync.py from the project's .harness/
echo ""
HARNESS_PROJECT_ROOT="$PROJECT_ROOT" python3 -I "$PROJECT_ROOT/.harness/bin/sync.py"

echo ""
echo "Next steps:"
step=1
echo "  $step. Edit harness.json (sourcePaths, testPaths, protectedPaths, deniedShellCommands, qa)."
step=$((step + 1))
echo "  $step. Wire scripts/build.sh and scripts/test.sh to your project."
step=$((step + 1))
if [ "$MIGRATED_INSTRUCTIONS" = 1 ]; then
    echo "  $step. Review the migrated project instructions in $RULES_PATH (trim or move deep reference docs to docs/ if scripts/check.sh warns on context size)."
else
    echo "  $step. Add your project layout and conventions to $RULES_PATH."
fi
step=$((step + 1))
if [ -n "$BACKED_UP_INSTRUCTIONS" ]; then
    echo "  $step. Merge any project instructions from$BACKED_UP_INSTRUCTIONS into $RULES_PATH, then remove the .pre-harness.bak file(s)."
    step=$((step + 1))
fi
if [ -n "$BACKED_UP_CONFIGS" ]; then
    echo "  $step. Merge any custom permissions or MCP servers from$BACKED_UP_CONFIGS into harness.json, re-run python3 .harness/bin/sync.py, then remove the .pre-harness.bak file(s)."
    step=$((step + 1))
fi
if [ "$STACK" != "none" ] && [ -f "$PROJECT_ROOT/.harness/stacks/$STACK/SETUP.md" ]; then
    echo "  $step. Follow .harness/stacks/$STACK/SETUP.md to install recommended MCPs, plugins, and skills."
    step=$((step + 1))
fi
echo "  $step. Run: scripts/update-harness.sh --status && python3 .harness/bin/doctor.py && scripts/check.sh"
