#!/bin/sh
# Emits the active checkout/worktree's Xcode workspace/project path for the Reviewer prompt
# so RenderPreview always targets this worktree rather than another open checkout.
set -eu

ROOT="${HARNESS_PROJECT_ROOT:-$(pwd)}"

python3 -I - "$ROOT" <<'PY'
import os
import sys
from pathlib import Path

root = Path(sys.argv[1]).resolve()
skip = {".git", ".harness", ".build", ".swiftpm", "DerivedData", "planning", "docs", "scripts"}

workspaces: list[Path] = []
projects: list[Path] = []

for dirpath, dirnames, _ in os.walk(root):
    p = Path(dirpath)
    # Prune skipped directories and never descend into .xcodeproj / .xcworkspace bundles.
    kept = []
    for d in sorted(dirnames):
        if d in skip:
            continue
        full = p / d
        if d.endswith(".xcworkspace"):
            workspaces.append(full)
            continue
        if d.endswith(".xcodeproj"):
            projects.append(full)
            continue
        kept.append(d)
    dirnames[:] = kept

target = (workspaces[0] if workspaces else (projects[0] if projects else None))
if target:
    print(
        f"Xcode workspace path for this run: {target} "
        f"(match this exact path in XcodeListWorkspaces or open it with XcodeOpenWorkspace before calling RenderPreview; "
        f"call XcodeCloseWorkspace afterward if you opened it)."
    )
PY
