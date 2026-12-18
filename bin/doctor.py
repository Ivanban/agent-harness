#!/usr/bin/env python3
"""Verifies CLI prerequisites, installed skills, MCP servers, and stack setup for a project.

Usage:
    python3 .harness/bin/doctor.py
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path


def load_config_module():
    mod_path = Path(__file__).resolve().parent / "harness-config.py"
    spec = importlib.util.spec_from_file_location("harness_config", mod_path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def run_check(cmd: str, cwd: Path) -> bool:
    result = subprocess.run(cmd, shell=True, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return result.returncode == 0


def main() -> int:
    hc = load_config_module()
    harness_dir = hc.find_harness_dir()
    project_root = hc.find_project_root()
    cfg = hc.load_merged_config(project_root, harness_dir)

    missing = 0
    print(f"Harness doctor: {cfg['projectName']} (stacks: {', '.join(cfg['stacks']) or 'none'})")

    # 0. Vendored harness provenance
    meta_path = harness_dir / ".vendored.json"
    if meta_path.is_file():
        meta = json.loads(meta_path.read_text(encoding="utf-8"))
        short_sha = str(meta.get("commit", "unknown"))[:12]
        ref = meta.get("ref", "unknown")
        mode = "local checkout" if meta.get("local") else "vendored"
        if meta.get("dirtySource"):
            mode += ", dirty source"
        print(f"Harness source: {mode} ({ref} @ {short_sha})")
    elif (harness_dir / ".git").exists():
        print("Harness source: Git submodule (consider migrating to vendored .harness via scripts/update-harness.sh)")

    # 1. Core + Stack CLI prerequisites
    print("\n== CLI prerequisites")
    core_prereqs = [
        {"name": "git", "check": "command -v git", "install": "Install Git"},
        {"name": "python3", "check": "command -v python3", "install": "Install Python 3"},
        {"name": "jq", "check": "command -v jq", "install": "Install jq (e.g. brew install jq or apt install jq; needed by scripts/follow-log.sh)"},
    ]
    seen_names: set[str] = set()
    for p in core_prereqs + cfg["prerequisites"]:
        name = p["name"]
        if name in seen_names:
            continue
        seen_names.add(name)
        if run_check(p["check"], project_root):
            print(f"  ok: {name}")
        else:
            print(f"  MISSING: {name} -> {p.get('install', 'install required tool')}")
            missing += 1

    # 2. Automation agents (optional unless running run-plan.sh)
    print("\n== Automation agent CLIs (for scripts/run-plan.sh)")
    for cli, hint in (
        ("claude", "Install Claude Code CLI (used for Planner and Reviewer)"),
        ("opencode", "Install OpenCode CLI (used for Executor and Tester)"),
    ):
        if run_check(f"command -v {cli}", project_root):
            print(f"  ok: {cli}")
        else:
            print(f"  note: {cli} not found in PATH ({hint})")

    # 3. Project contract scripts
    print("\n== Project contract scripts")
    for rel in ("scripts/build.sh", "scripts/test.sh", "scripts/automation.env"):
        path = project_root / rel
        if path.is_file():
            print(f"  ok: {rel}")
        else:
            print(f"  MISSING: {rel}")
            missing += 1
    ui_test_script = project_root / "scripts" / "ui-test.sh"
    if ui_test_script.is_file():
        if os.access(ui_test_script, os.X_OK):
            print("  ok: scripts/ui-test.sh (optional UI test runner)")
        else:
            print("  MISSING: scripts/ui-test.sh is not executable (run: chmod +x scripts/ui-test.sh)")
            missing += 1

    # 4. Skills
    print("\n== Skills (.agents/skills/)")
    skills = cfg["skills"]
    if not skills:
        print("  (none configured in harness.json)")
    else:
        for skill in skills:
            skill_md = project_root / ".agents" / "skills" / skill / "SKILL.md"
            if skill_md.is_file():
                print(f"  ok: {skill}")
            else:
                sync_hints = [
                    sc.get("syncScript")
                    for sc in cfg["stackSkillConfigs"]
                    if sc.get("syncScript")
                ]
                hint = f" (run: {sync_hints[0]})" if sync_hints else ""
                print(f"  MISSING: {skill}{hint}")
                missing += 1

    # 5. MCP servers
    print("\n== MCP servers")
    if not cfg["mcpServers"]:
        print("  (none configured)")
    else:
        mcp_ok = (project_root / ".mcp.json").is_file()
        for name, entry in sorted(cfg["mcpServers"].items()):
            purpose = entry.get("purpose", "")
            status = "configured" if mcp_ok else "not synced (run sync.py)"
            print(f"  {status}: {name}" + (f" — {purpose}" if purpose else ""))

    # 6. Agent plugins & manual setup reminders
    if cfg["agentPlugins"]:
        print("\n== Recommended agent plugins & IDE setup")
        for plugin in cfg["agentPlugins"]:
            print(f"  plugin: {plugin['name']} ({plugin.get('agent', 'agent')}) — for {plugin.get('requiredFor', 'stack')}")
            if plugin.get("install"):
                print(f"    install: {plugin['install']}")
            if plugin.get("manualSetup"):
                print(f"    manual:  {plugin['manualSetup']}")

    # 7. Stack SETUP.md pointers
    setup_docs = [
        f"{cfg['harnessRelDir']}/stacks/{s}/SETUP.md"
        for s in cfg["stacks"]
        if (harness_dir / "stacks" / s / "SETUP.md").is_file()
    ]
    if setup_docs:
        print("\n== Stack setup guides")
        for doc in setup_docs:
            print(f"  {doc}")

    print()
    if missing:
        print(f"Doctor finished with {missing} missing item(s).")
        return 1
    print("Doctor passed: environment is ready.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
