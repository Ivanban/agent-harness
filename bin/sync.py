#!/usr/bin/env python3
"""Synchronizes harness-managed files in a project from harness.json + stack.json.

Usage:
    python3 .harness/bin/sync.py [--check]

Writes (or with --check, verifies up-to-date):
    - AGENTS.md, CLAUDE.md
    - .claude/settings.json, .claude/automation-settings.json, .claude/spec-editor-settings.json
    - .mcp.json (when MCP servers are configured)
    - opencode.json, .opencode/agents/executor.md, .opencode/agents/tester.md
    - scripts/{run-plan.sh,check.sh,follow-log.sh,clean-run.sh,update-harness.sh} wrappers
    - bundled stack skills (for stacks using strategy "bundled")
    - .claude/skills -> ../.agents/skills symlink (when .agents/skills exists)
"""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import stat
import sys
from pathlib import Path
from typing import Any

sys.dont_write_bytecode = True


def load_config_module():
    mod_path = Path(__file__).resolve().parent / "harness-config.py"
    spec = importlib.util.spec_from_file_location("harness_config", mod_path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def to_claude_path(pattern: str) -> str:
    if pattern.startswith("**/") or pattern.startswith("/"):
        return pattern
    return f"/{pattern}"


def to_opencode_path(pattern: str) -> str:
    p = pattern.lstrip("/")
    if p.startswith("**/"):
        p = p[3:]
    if p.endswith("/**"):
        p = f"{p[:-2]}*"
    return f"*{p}"


def render_claude_settings(cfg: dict[str, Any], hc: Any) -> str:
    deny_paths = hc.dedupe(
        [
            ".agents/skills/**",
            ".harness/**",
            "harness.json",
            "scripts/**",
            ".claude/settings.json",
            ".claude/settings.local.json",
            ".claude/automation-settings.json",
            ".claude/spec-editor-settings.json",
            "opencode.json",
            ".opencode/agents/**",
            ".mcp.json",
        ]
        + [p for p in cfg["protectedPaths"] if p not in cfg["askPaths"]]
    )
    deny_shell = hc.dedupe(hc.UNIVERSAL_DENIED_SHELL + cfg["deniedShellCommands"])
    ask_paths = hc.dedupe(["AGENTS.md", "CLAUDE.md"] + cfg["askPaths"])

    deny: list[str] = [f"Edit({to_claude_path(p)})" for p in deny_paths]
    deny.extend(f"Bash({cmd})" for cmd in deny_shell)

    ask: list[str] = [f"Edit({to_claude_path(p)})" for p in ask_paths]
    ask.append("Bash(rm *)")

    doc: dict[str, Any] = {
        "permissions": {
            "deny": deny,
            "ask": ask,
        }
    }
    if cfg["mcpServers"]:
        doc["enabledMcpjsonServers"] = sorted(cfg["mcpServers"].keys())
    return json.dumps(doc, indent=2) + "\n"


def render_claude_automation_settings(cfg: dict[str, Any], hc: Any) -> str:
    deny_paths = hc.dedupe(
        [
            "docs/spec/**",
            "docs/design/**",
        ]
        + cfg["sourcePaths"]
        + [
            ".agents/skills/**",
            ".harness/**",
            "harness.json",
            "scripts/**",
        ]
        + cfg["protectedPaths"]
        + [
            ".claude/**",
            "opencode.json",
            ".opencode/**",
            ".mcp.json",
            "AGENTS.md",
            "CLAUDE.md",
        ]
    )
    deny_shell = hc.dedupe(hc.UNIVERSAL_DENIED_SHELL + cfg["deniedShellCommands"])

    deny: list[str] = []
    for p in deny_paths:
        cp = to_claude_path(p)
        deny.append(f"Edit({cp})")
        deny.append(f"Write({cp})")
    deny.extend(f"Bash({cmd})" for cmd in deny_shell)

    doc: dict[str, Any] = {
        "permissions": {
            "deny": deny,
        }
    }
    if cfg["mcpServers"]:
        doc["enabledMcpjsonServers"] = sorted(cfg["mcpServers"].keys())
    return json.dumps(doc, indent=2) + "\n"


def render_claude_spec_editor_settings(cfg: dict[str, Any], hc: Any) -> str:
    # Runs only after explicit developer approval ([1..N], [a], or [d] in run-plan.sh),
    # so file edits are allowed on whatever target file the developer approved; keep shell off.
    doc: dict[str, Any] = {
        "permissions": {
            "deny": ["Bash(*)"],
        }
    }
    if cfg["mcpServers"]:
        doc["enabledMcpjsonServers"] = sorted(cfg["mcpServers"].keys())
    return json.dumps(doc, indent=2) + "\n"


def render_mcp_json(cfg: dict[str, Any]) -> str | None:
    servers: dict[str, Any] = {}
    for name in sorted(cfg["mcpServers"].keys()):
        entry = cfg["mcpServers"][name]
        if "claude" in entry:
            servers[name] = entry["claude"]
    if not servers:
        return None
    return json.dumps({"mcpServers": servers}, indent=2) + "\n"


def render_opencode_json(cfg: dict[str, Any], hc: Any) -> str:
    doc: dict[str, Any] = {
        "$schema": "https://opencode.ai/config.json",
    }
    oc_servers: dict[str, Any] = {}
    for name in sorted(cfg["mcpServers"].keys()):
        entry = cfg["mcpServers"][name]
        if "opencode" in entry:
            oc_servers[name] = entry["opencode"]
    if oc_servers:
        doc["mcp"] = {"servers": oc_servers}

    deny_paths = hc.dedupe(
        [
            "docs/spec/**",
            "docs/design/**",
            ".agents/skills/**",
            ".harness/**",
            "harness.json",
            "scripts/**",
        ]
        + [p for p in cfg["protectedPaths"] if p not in cfg["askPaths"]]
        + [
            ".claude/settings.json",
            ".claude/settings.local.json",
            ".claude/automation-settings.json",
            ".claude/spec-editor-settings.json",
            "opencode.json",
            ".opencode/agents/**",
            ".mcp.json",
        ]
    )
    ask_paths = hc.dedupe(["AGENTS.md", "CLAUDE.md"] + cfg["askPaths"])
    deny_shell = hc.dedupe(hc.UNIVERSAL_DENIED_SHELL + cfg["deniedShellCommands"])

    perms: list[dict[str, str]] = []
    for p in deny_paths:
        perms.append({"action": "edit", "resource": to_opencode_path(p), "effect": "deny"})
    for p in ask_paths:
        perms.append({"action": "edit", "resource": to_opencode_path(p), "effect": "ask"})
    for cmd in deny_shell:
        perms.append({"action": "shell", "resource": cmd, "effect": "deny"})
    perms.append({"action": "shell", "resource": "rm *", "effect": "ask"})

    doc["permissions"] = perms
    return json.dumps(doc, indent=2) + "\n"


def format_rules_phrase(cfg: dict[str, Any]) -> str:
    all_rules = cfg["stackRules"] + cfg["projectRules"]
    if not all_rules:
        return "any project rules in `docs/`"
    return ", ".join(f"`{r}`" for r in all_rules)


def render_opencode_executor(cfg: dict[str, Any], hc: Any) -> str:
    extra_deny = hc.dedupe(
        ["AGENTS.md", "CLAUDE.md"]
        + cfg["askPaths"]
        + ["planning/run/**", "planning/tasks/done/**", "planning/plans/**", "planning/feedback/**"]
    )
    lines = [
        "---",
        "description: Implements one task file in an automated run (AGENTS.md)",
        "mode: primary",
        "steps: 80",
        "permissions:",
    ]
    for p in extra_deny:
        lines.extend(
            [
                "  - action: edit",
                f'    resource: "{to_opencode_path(p)}"',
                "    effect: deny",
            ]
        )
    lines.extend(
        [
            "  - action: shell",
            '    resource: "rm *"',
            "    effect: allow",
            "  - action: shell",
            '    resource: "rm -r*"',
            "    effect: deny",
            "  - action: shell",
            '    resource: "git log*"',
            "    effect: deny",
            "  - action: shell",
            '    resource: "git show*"',
            "    effect: deny",
            "---",
            "",
            f"You are the Executor of the {cfg['projectName']} project, in an automated run with no developer available.",
            f"Follow `AGENTS.md`, the stack and project rules ({format_rules_phrase(cfg)}), and the section \"Executor and Tester\" in `{cfg['harnessRelDir']}/core/docs/AUTOMATION.md`.",
            "The prompt names the task file. Implement only that task.",
            "",
        ]
    )
    return "\n".join(lines)


def render_opencode_tester(cfg: dict[str, Any]) -> str:
    allow_paths = list(cfg["testPaths"]) + [
        "planning/tasks/pending/**",
        "planning/QUESTIONS.md",
        "planning/questions/**",
    ]
    lines = [
        "---",
        "description: Writes the tests of one test task in an automated run (the script runs them)",
        "mode: primary",
        "steps: 60",
        "permissions:",
        "  - action: edit",
        '    resource: "*"',
        "    effect: deny",
    ]
    for p in allow_paths:
        lines.extend(
            [
                "  - action: edit",
                f'    resource: "{to_opencode_path(p)}"',
                "    effect: allow",
            ]
        )
    lines.extend(
        [
            # The last matching rule wins: testers may compile tests, never run them.
            "  - action: shell",
            '    resource: "*scripts/test.sh*"',
            "    effect: deny",
            "  - action: shell",
            '    resource: "*scripts/ui-test.sh*"',
            "    effect: deny",
            "  - action: shell",
            '    resource: "*scripts/check.sh*"',
            "    effect: deny",
            "  - action: shell",
            '    resource: "*scripts/test.sh --build-only*"',
            "    effect: allow",
            "  - action: shell",
            '    resource: "*scripts/ui-test.sh --build-only*"',
            "    effect: allow",
            "  - action: shell",
            '    resource: "git log*"',
            "    effect: deny",
            "  - action: shell",
            '    resource: "git show*"',
            "    effect: deny",
            "---",
            "",
            f"You are the Tester of the {cfg['projectName']} project, in an automated run with no developer available.",
            f"Follow `AGENTS.md`, the stack and project rules ({format_rules_phrase(cfg)}), and the section \"Executor and Tester\" in `{cfg['harnessRelDir']}/core/docs/AUTOMATION.md`.",
            "The prompt names the task file. Never change production code outside the test paths listed in `Files`.",
            "",
            "Tester rules:",
            "- Derive all expected values, behaviors, and assertions strictly from the spec (worked examples and quoted rules).",
            "- For unit test tasks (`Verification: unit`): read public declarations and doc comments only, never function bodies.",
            "- For UI test tasks (`Verification: ui-test`): you may read view/UI files to inspect accessibility/test identifiers and UI control structure (element types, containers, hierarchy) so you can write accurate UI queries directly without exploratory probe tests; still derive all expected behaviors and assertions strictly from the spec (never read business-logic implementation bodies).",
            "- Edit only test paths listed in `Files`.",
            "- Never run tests. Before the handover only check that they compile: `scripts/test.sh --build-only` for unit tests, `scripts/ui-test.sh --build-only` for UI tests (or `scripts/test.sh --build-only` when `ui-test.sh` has no such option). The script runs them after the handover and gives you the log if any fail.",
            "- After a failure: fix a wrong test, but never alter expected values to match buggy code: mark code defects using the stack's known-issue mechanism + the spec rule (`<spec>/<ID>`) and report them in the handover. For spec bugs, log them in `planning/QUESTIONS.md` (`AGENTS.md`, Specs are truth).",
            "- Hand over: the tests written and the spec rule (`<spec>/<ID>`) each covers, the compile result, and any marked defects. No pass/fail counts.",
            "",
        ]
    )
    return "\n".join(lines)


def render_script_wrapper(rel_harness: str, script_name: str) -> str:
    return (
        "#!/bin/sh\n"
        f"# Managed by {rel_harness}/bin/sync.py — do not edit directly.\n"
        "set -eu\n"
        'export HARNESS_PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"\n'
        f'exec "$HARNESS_PROJECT_ROOT/{rel_harness}/core/scripts/{script_name}" "$@"\n'
    )


def render_bin_python_wrapper(rel_harness: str, script_name: str) -> str:
    return (
        "#!/bin/sh\n"
        f"# Managed by {rel_harness}/bin/sync.py — do not edit directly.\n"
        "set -eu\n"
        'export HARNESS_PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"\n'
        f'exec python3 -I "$HARNESS_PROJECT_ROOT/{rel_harness}/bin/{script_name}" "$@"\n'
    )


def sync_file(path: Path, content: str, executable: bool, check_only: bool, drifted: list[str], root: Path) -> None:
    rel = str(path.relative_to(root))
    existing = path.read_text(encoding="utf-8") if path.is_file() and not path.is_symlink() else None
    mode_ok = True
    if executable and path.is_file():
        mode_ok = bool(path.stat().st_mode & stat.S_IXUSR)

    if existing == content and mode_ok:
        return
    if check_only:
        drifted.append(rel)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        path.unlink()
    path.write_text(content, encoding="utf-8")
    if executable:
        st = path.stat().st_mode
        path.chmod(st | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    print(f"synced: {rel}")


def sync_bundled_skills(
    cfg: dict[str, Any],
    harness_dir: Path,
    project_root: Path,
    check_only: bool,
    drifted: list[str],
) -> None:
    enabled = set(cfg["skills"])
    for sc in cfg["stackSkillConfigs"]:
        if sc.get("strategy") != "bundled":
            continue
        stack_skills_dir = harness_dir / "stacks" / sc["stack"] / "skills"
        if not stack_skills_dir.is_dir():
            continue
        candidates = [s["name"] for s in sc.get("recommended", [])] + [s["name"] for s in sc.get("optional", [])]
        for skill_name in candidates:
            if enabled and skill_name not in enabled:
                continue
            src = stack_skills_dir / skill_name
            if not src.is_dir():
                continue
            dst = project_root / ".agents" / "skills" / skill_name
            for src_file in sorted(src.rglob("*")):
                if src_file.is_dir():
                    continue
                rel_sub = src_file.relative_to(src)
                dst_file = dst / rel_sub
                content = src_file.read_text(encoding="utf-8")
                sync_file(dst_file, content, False, check_only, drifted, project_root)


def _symlink_points_into(link_path: Path, target_dir: Path) -> bool:
    try:
        raw_target = os.readlink(link_path)
        resolved_dir = target_dir.resolve()
        lex = Path(os.path.normpath(os.path.join(str(link_path.parent.resolve()), raw_target)))
        lex_parent_resolved = lex.parent.resolve() / lex.name
        if lex_parent_resolved == resolved_dir or resolved_dir in lex_parent_resolved.parents:
            return True
        resolved_target = (link_path.parent / raw_target).resolve()
        return resolved_target == resolved_dir or resolved_dir in resolved_target.parents
    except OSError:
        return False


def _paths_identical(a: Path, b: Path) -> bool:
    if a.is_symlink() or b.is_symlink():
        return a.is_symlink() and b.is_symlink() and os.readlink(a) == os.readlink(b)
    if a.is_file() and b.is_file():
        try:
            return a.read_bytes() == b.read_bytes()
        except OSError:
            return False
    if a.is_dir() and b.is_dir():
        try:
            a_entries = sorted(p.name for p in a.iterdir())
            b_entries = sorted(p.name for p in b.iterdir())
        except OSError:
            return False
        if a_entries != b_entries:
            return False
        return all(_paths_identical(a / name, b / name) for name in a_entries)
    return False


def ensure_claude_skills_symlink(project_root: Path, check_only: bool, drifted: list[str]) -> bool:
    agents_skills = project_root / ".agents" / "skills"
    link = project_root / ".claude" / "skills"
    target = "../.agents/skills"

    has_agents_dir = agents_skills.is_dir()
    has_real_claude_dir = link.is_dir() and not link.is_symlink()
    if not has_agents_dir and not has_real_claude_dir:
        return True

    if has_agents_dir and link.is_symlink() and os.readlink(link) == target:
        return True

    if check_only:
        drifted.append(".claude/skills (symlink -> ../.agents/skills)")
        return True

    if link.is_file() and not link.is_symlink():
        print(
            "error: .claude/skills is a regular file; move or remove it manually before symlinking to ../.agents/skills",
            file=sys.stderr,
        )
        return False

    link.parent.mkdir(parents=True, exist_ok=True)

    if has_real_claude_dir:
        if not agents_skills.exists() and not agents_skills.is_symlink():
            agents_skills.parent.mkdir(parents=True, exist_ok=True)
            shutil.move(str(link), str(agents_skills))
            print("migrate: .claude/skills -> .agents/skills")
            link.symlink_to(target)
            print("synced: .claude/skills -> ../.agents/skills")
            return True

        if not has_agents_dir:
            print(
                "error: .agents/skills exists but is not a directory; resolve manually before syncing .claude/skills",
                file=sys.stderr,
            )
            return False

        to_remove: list[Path] = []
        to_move: list[tuple[Path, Path]] = []
        conflicts: list[str] = []

        for child in sorted(link.iterdir()):
            if child.name == ".DS_Store" and child.is_file() and not child.is_symlink():
                to_remove.append(child)
                continue

            dst = agents_skills / child.name
            if child.is_symlink():
                if _symlink_points_into(child, agents_skills):
                    to_remove.append(child)
                elif not dst.exists() and not dst.is_symlink():
                    to_move.append((child, dst))
                elif dst.is_symlink() and os.readlink(dst) == os.readlink(child):
                    to_remove.append(child)
                else:
                    conflicts.append(
                        f".claude/skills/{child.name} (symlink -> {os.readlink(child)}) conflicts with .agents/skills/{child.name}"
                    )
            else:
                if not dst.exists() and not dst.is_symlink():
                    to_move.append((child, dst))
                elif _paths_identical(child, dst):
                    to_remove.append(child)
                else:
                    conflicts.append(f".claude/skills/{child.name} differs from .agents/skills/{child.name}")

        if conflicts:
            print(
                "error: cannot replace .claude/skills with symlink -> ../.agents/skills due to conflicting skill(s):",
                file=sys.stderr,
            )
            for msg in conflicts:
                print(f"  - {msg}", file=sys.stderr)
            print(
                "Resolve the conflict manually (merge into .agents/skills/ and remove the duplicate from .claude/skills/), "
                "then re-run sync.py.",
                file=sys.stderr,
            )
            return False

        for child, dst in to_move:
            shutil.move(str(child), str(dst))
            print(f"migrate: .claude/skills/{child.name} -> .agents/skills/{child.name}")

        for child in to_remove:
            if child.is_symlink() or child.is_file():
                child.unlink()
            elif child.is_dir():
                shutil.rmtree(child)

        link.rmdir()
    elif link.is_symlink():
        link.unlink()

    link.symlink_to(target)
    print("synced: .claude/skills -> ../.agents/skills")
    return True


def main(argv: list[str]) -> int:
    check_only = "--check" in argv[1:]
    hc = load_config_module()
    harness_dir = hc.find_harness_dir()
    project_root = hc.find_project_root()
    cfg = hc.load_merged_config(project_root, harness_dir)

    drifted: list[str] = []

    agents_md = (harness_dir / "core" / "AGENTS.md").read_text(encoding="utf-8")
    claude_md = (harness_dir / "core" / "CLAUDE.md").read_text(encoding="utf-8")

    sync_file(project_root / "AGENTS.md", agents_md, False, check_only, drifted, project_root)
    sync_file(project_root / "CLAUDE.md", claude_md, False, check_only, drifted, project_root)
    sync_file(
        project_root / ".claude" / "settings.json",
        render_claude_settings(cfg, hc),
        False,
        check_only,
        drifted,
        project_root,
    )
    sync_file(
        project_root / ".claude" / "automation-settings.json",
        render_claude_automation_settings(cfg, hc),
        False,
        check_only,
        drifted,
        project_root,
    )
    sync_file(
        project_root / ".claude" / "spec-editor-settings.json",
        render_claude_spec_editor_settings(cfg, hc),
        False,
        check_only,
        drifted,
        project_root,
    )

    mcp_content = render_mcp_json(cfg)
    if mcp_content is not None:
        sync_file(project_root / ".mcp.json", mcp_content, False, check_only, drifted, project_root)

    sync_file(
        project_root / "opencode.json",
        render_opencode_json(cfg, hc),
        False,
        check_only,
        drifted,
        project_root,
    )
    sync_file(
        project_root / ".opencode" / "agents" / "executor.md",
        render_opencode_executor(cfg, hc),
        False,
        check_only,
        drifted,
        project_root,
    )
    sync_file(
        project_root / ".opencode" / "agents" / "tester.md",
        render_opencode_tester(cfg),
        False,
        check_only,
        drifted,
        project_root,
    )

    for script_name in ("run-plan.sh", "check.sh", "follow-log.sh", "clean-run.sh"):
        sync_file(
            project_root / "scripts" / script_name,
            render_script_wrapper(cfg["harnessRelDir"], script_name),
            True,
            check_only,
            drifted,
            project_root,
        )
    sync_file(
        project_root / "scripts" / "update-harness.sh",
        render_bin_python_wrapper(cfg["harnessRelDir"], "update.py"),
        True,
        check_only,
        drifted,
        project_root,
    )

    sync_bundled_skills(cfg, harness_dir, project_root, check_only, drifted)
    if not ensure_claude_skills_symlink(project_root, check_only, drifted):
        return 1

    if check_only:
        if drifted:
            print("error: harness-managed files are out of sync:", file=sys.stderr)
            for item in drifted:
                print(f"  - {item}", file=sys.stderr)
            print(f"Run: python3 {cfg['harnessRelDir']}/bin/sync.py", file=sys.stderr)
            return 1
        print("ok: harness-managed files are in sync")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
