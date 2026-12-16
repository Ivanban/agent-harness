#!/bin/bash
# Cleans planning/run/ after a run's branch is merged.
# Keeps run.log in planning/run/archive/<date>-<branch>/ (timings,
# for comparing runs and the harness review). Deletes the agent, check, plan, arbiter, and review logs,
# the transient design brief, and the run state (base-*, review-round, qa-round, status.tsv).
# Everything in planning/run/ is ignored by git.
#
# Usage, on main with a clean working tree:  scripts/clean-run.sh
set -eu
REPO_ROOT="${HARNESS_PROJECT_ROOT:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
cd "$REPO_ROOT"
RUN_DIR=planning/run

branch=$(git rev-parse --abbrev-ref HEAD)
case "$branch" in
    auto/*) echo "You are on $branch: merge it and switch to main first."; exit 1 ;;
esac
[ -z "$(git status --porcelain)" ] || { echo "Working tree not clean. Commit or stash first."; exit 1; }
[ -d "$RUN_DIR" ] || { echo "Nothing to clean."; exit 0; }

# Name the archive after the last run's branch (from its base file), or the date if there is none.
last=$(ls -t "$RUN_DIR"/base-* 2>/dev/null | head -1 || true)
name=$(date '+%Y%m%d-%H%M')
[ -n "$last" ] && name="$name-$(basename "$last" | sed 's/^base-//')"
archive="$RUN_DIR/archive/$name"
mkdir -p "$archive"

[ -f "$RUN_DIR/run.log" ] && mv "$RUN_DIR/run.log" "$archive/"
rmdir "$archive" 2>/dev/null && echo "Nothing to archive." || echo "Archived run.log to $archive"

rm -rf "$RUN_DIR/logs" "$RUN_DIR/verdicts" "$RUN_DIR/arbiter"
rm -f "$RUN_DIR"/base-* "$RUN_DIR/review-round" "$RUN_DIR/qa-round" "$RUN_DIR/status.tsv" "$RUN_DIR/design-brief.md" "$RUN_DIR"/*.png
echo "Deleted the run logs and state. Size now: $(du -sh "$RUN_DIR" | cut -f1)"
