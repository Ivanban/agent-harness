#!/usr/bin/env python3
"""Loads and merges stack.json manifests with the project's harness.json.

Used by sync.py, update.py, doctor.py, run-plan.sh, and check.sh. Pure Python stdlib.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import sys
from pathlib import Path
from typing import Any


DEFAULT_HARNESS_REPO = "https://github.com/Ivanban/agent-harness.git"
DEFAULT_HARNESS_REF = "main"

UNIVERSAL_PROTECTED_PATHS = [
    "docs/spec/**",
    "docs/design/**",
    ".agents/skills/**",
    ".harness",
    ".harness/**",
    "harness.json",
    "scripts/**",
    ".claude/**",
    "opencode.json",
    ".opencode/**",
    ".mcp.json",
    "AGENTS.md",
    "CLAUDE.md",
]

UNIVERSAL_EXECUTOR_EXTRA_DENY = [
    "planning/tasks/done/**",
    "planning/PLAN.md",
    "planning/plans/**",
    "planning/feedback/**",
    "planning/reviews/**",
    "planning/run/**",
]

UNIVERSAL_DENIED_SHELL = [
    "git commit *",
    "git push *",
    "git reset *",
    "git rebase *",
    "git clean *",
]


def dedupe(items: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for item in items:
        if item and item not in seen:
            seen.add(item)
            out.append(item)
    return out


def glob_to_regex(pattern: str) -> re.Pattern[str]:
    """Converts a POSIX glob pattern supporting **, *, and ? to a full-string regex."""
    p = pattern.lstrip("/")
    i = 0
    n = len(p)
    parts: list[str] = ["^"]
    while i < n:
        if p[i : i + 3] == "**/":
            parts.append("(?:.*/)?")
            i += 3
        elif p[i : i + 2] == "**":
            parts.append(".*")
            i += 2
        elif p[i] == "*":
            parts.append("[^/]*")
            i += 1
        elif p[i] == "?":
            parts.append("[^/]")
            i += 1
        else:
            parts.append(re.escape(p[i]))
            i += 1
    parts.append("$")
    return re.compile("".join(parts))


def normalize_rel_path(path: str) -> str:
    p = path.strip()
    while p.startswith("./"):
        p = p[2:]
    return p.lstrip("/")


def match_glob(path: str, pattern: str) -> bool:
    clean_path = normalize_rel_path(path)
    if pattern.endswith("/**"):
        prefix = normalize_rel_path(pattern[:-3])
        if clean_path == prefix or clean_path.startswith(prefix + "/"):
            return True
    return glob_to_regex(pattern).match(clean_path) is not None


def find_harness_dir() -> Path:
    return Path(__file__).resolve().parent.parent


def find_project_root() -> Path:
    env_root = os.environ.get("HARNESS_PROJECT_ROOT")
    if env_root:
        return Path(env_root).resolve()
    harness_dir = find_harness_dir()
    if harness_dir.name == ".harness":
        return harness_dir.parent.resolve()
    return Path.cwd().resolve()


def load_json(path: Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise ValueError(f"{path} must contain a JSON object")
    return data


def load_merged_config(
    project_root: Path | None = None,
    harness_dir: Path | None = None,
) -> dict[str, Any]:
    harness_dir = harness_dir or find_harness_dir()
    project_root = project_root or find_project_root()
    manifest_path = project_root / "harness.json"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"Missing {manifest_path}")

    project = load_json(manifest_path)
    stacks: list[str] = list(project.get("stacks", []))

    protected_paths: list[str] = []
    ask_paths: list[str] = []
    denied_shell: list[str] = []
    mcp_servers: dict[str, Any] = {}
    agent_plugins: list[dict[str, Any]] = []
    prerequisites: list[dict[str, Any]] = []
    stack_rules: list[str] = []
    stack_automation: list[str] = []
    stack_skill_configs: list[dict[str, Any]] = []
    role_tools: dict[str, list[str]] = {"planner": [], "reviewer": []}
    tool_vars: dict[str, str] = {}
    review_preflights: list[str] = []
    review_preflight_verifications: list[str] = []
    review_lock_verifications: list[str] = []
    slot_env_script: str = ""
    review_context_script: str = ""
    stack_manifests: dict[str, dict[str, Any]] = {}

    rel_harness = os.path.relpath(harness_dir, project_root).replace(os.sep, "/")

    for stack_name in stacks:
        stack_dir = harness_dir / "stacks" / stack_name
        stack_json_path = stack_dir / "stack.json"
        if not stack_json_path.is_file():
            raise FileNotFoundError(
                f"Stack '{stack_name}' not found at {stack_json_path} "
                f"(run scripts/update-harness.sh to vendor configured stacks)"
            )
        sm = load_json(stack_json_path)
        stack_manifests[stack_name] = sm

        protected_paths.extend(sm.get("defaultProtectedPaths", []))
        ask_paths.extend(sm.get("defaultAskPaths", []))
        denied_shell.extend(sm.get("defaultDeniedShellCommands", []))
        for name, cfg in (sm.get("mcpServers") or {}).items():
            mcp_servers[name] = dict(cfg)
        agent_plugins.extend(sm.get("agentPlugins", []))
        prerequisites.extend(sm.get("prerequisites", []))
        if sm.get("reviewPreflight"):
            review_preflights.append(str(sm["reviewPreflight"]))
        review_preflight_verifications.extend(sm.get("reviewPreflightWhenVerification") or [])
        review_lock_verifications.extend(sm.get("reviewLockWhenVerification") or [])
        if sm.get("slotEnvScript"):
            slot_env_script = f"{rel_harness}/stacks/{stack_name}/{str(sm['slotEnvScript']).lstrip('/')}"
        if sm.get("reviewContextScript"):
            review_context_script = f"{rel_harness}/stacks/{stack_name}/{str(sm['reviewContextScript']).lstrip('/')}"
        for role in ("planner", "reviewer"):
            role_tools[role].extend((sm.get("roleTools") or {}).get(role, []))
        for var_name, var_val in (sm.get("toolVars") or {}).items():
            tool_vars[var_name] = str(var_val)
        if (stack_dir / "rules.md").is_file():
            stack_rules.append(f"{rel_harness}/stacks/{stack_name}/rules.md")
        if (stack_dir / "automation.md").is_file():
            stack_automation.append(f"{rel_harness}/stacks/{stack_name}/automation.md")
        if sm.get("skills"):
            sc = dict(sm["skills"])
            sc["stack"] = stack_name
            stack_skill_configs.append(sc)

    # Apply project overrides
    protected_paths.extend(project.get("protectedPaths", []))
    ask_paths.extend(project.get("askPaths", []))
    denied_shell.extend(project.get("deniedShellCommands", []))

    for name, cfg in (project.get("mcpServers") or {}).items():
        mcp_servers[name] = dict(cfg)
    for disabled in project.get("disabledMcpServers", []):
        mcp_servers.pop(disabled, None)

    unique_preflights = dedupe(review_preflights)
    if len(unique_preflights) == 1:
        review_preflight = unique_preflights[0]
    elif len(unique_preflights) > 1:
        review_preflight = " && ".join(f"({cmd})" for cmd in unique_preflights)
    else:
        review_preflight = ""

    if "reviewPreflight" in project:
        review_preflight = project["reviewPreflight"] or ""
    if "reviewPreflightWhenVerification" in project:
        review_preflight_verifications = list(project["reviewPreflightWhenVerification"] or [])
    if "reviewLockWhenVerification" in project:
        review_lock_verifications = list(project["reviewLockWhenVerification"] or [])
    if "slotEnvScript" in project:
        slot_env_script = str(project["slotEnvScript"] or "")
    if "reviewContextScript" in project:
        review_context_script = str(project["reviewContextScript"] or "")

    for role in ("planner", "reviewer"):
        role_tools[role].extend((project.get("roleTools") or {}).get(role, []))
    for var_name, var_val in (project.get("toolVars") or {}).items():
        tool_vars[var_name] = str(var_val)

    project_rules: list[str] = list(project.get("projectRules", []))
    if not project_rules:
        for p in sorted((project_root / "docs").glob("*-rules.md")) if (project_root / "docs").is_dir() else []:
            project_rules.append(f"docs/{p.name}")

    qa_cfg = project.get("qa") or {}
    qa_target = qa_cfg.get("target") or "your QA environment"
    qa_language = qa_cfg.get("language") or ""

    harness_cfg = project.get("harness") or {}
    harness_repo = str(harness_cfg.get("repo") or DEFAULT_HARNESS_REPO)
    harness_ref = str(harness_cfg.get("ref") or DEFAULT_HARNESS_REF)

    parallel_cfg = project.get("parallel") or {}
    parallel_max_slots = max(1, int(parallel_cfg.get("maxSlots", 3)))
    parallel_worktree_dir = str(parallel_cfg.get("worktreeDir") or "")

    return {
        "projectName": project.get("projectName") or project_root.name,
        "harness": {
            "repo": harness_repo,
            "ref": harness_ref,
        },
        "harnessRelDir": rel_harness,
        "stacks": stacks,
        "stackRules": dedupe(stack_rules),
        "stackAutomation": dedupe(stack_automation),
        "projectRules": dedupe(project_rules),
        "sourcePaths": dedupe(list(project.get("sourcePaths", []))),
        "testPaths": dedupe(list(project.get("testPaths", []))),
        "protectedPaths": dedupe(protected_paths),
        "askPaths": dedupe(ask_paths),
        "deniedShellCommands": dedupe(denied_shell),
        "mcpServers": mcp_servers,
        "agentPlugins": agent_plugins,
        "prerequisites": prerequisites,
        "skills": list(project.get("skills", [])),
        "stackSkillConfigs": stack_skill_configs,
        "roleTools": {
            "planner": dedupe(role_tools["planner"]),
            "reviewer": dedupe(role_tools["reviewer"]),
        },
        "toolVars": tool_vars,
        "reviewPreflight": review_preflight,
        "reviewPreflightWhenVerification": dedupe(review_preflight_verifications),
        "reviewLockWhenVerification": dedupe(review_lock_verifications),
        "slotEnvScript": slot_env_script,
        "reviewContextScript": review_context_script,
        "parallel": {
            "maxSlots": parallel_max_slots,
            "worktreeDir": parallel_worktree_dir,
        },
        "qa": {
            "target": qa_target,
            "language": qa_language,
        },
        "tokenBudget": int(project.get("tokenBudget", 4000)),
        "stackManifests": stack_manifests,
    }


def verify_paths(cfg: dict[str, Any], role: str, task_file: str, paths: list[str]) -> list[str]:
    bad: list[str] = []
    questions = "planning/QUESTIONS.md"
    task_clean = normalize_rel_path(task_file) if task_file else ""
    executor_denied = dedupe(
        UNIVERSAL_PROTECTED_PATHS + UNIVERSAL_EXECUTOR_EXTRA_DENY + cfg["protectedPaths"]
    )
    test_paths = cfg["testPaths"]

    for raw in paths:
        p = normalize_rel_path(raw)
        if not p:
            continue
        if role == "planner_reviewer":
            if not match_glob(p, "planning/**"):
                bad.append(p)
        elif role == "tester":
            allowed = (
                (p == questions)
                or match_glob(p, "planning/questions/**")
                or (task_clean and p == task_clean)
                or any(match_glob(p, pat) for pat in test_paths)
            )
            if not allowed:
                bad.append(p)
        elif role == "executor":
            if any(match_glob(p, pat) for pat in executor_denied):
                bad.append(p)
        elif role == "spec_editor":
            allowed = (
                (p == questions)
                or match_glob(p, "planning/questions/**")
                or match_glob(p, "docs/spec/**")
            )
            if not allowed:
                bad.append(p)
        else:
            raise ValueError(f"Unknown role: {role}")
    return bad


def expand_tool_vars(items: list[str], tool_vars: dict[str, str]) -> list[str]:
    """Expands ${VAR} placeholders using os.environ first, falling back to stack/project toolVars."""
    pattern = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}")

    def _replace(match: re.Match[str]) -> str:
        name = match.group(1)
        env_val = os.environ.get(name)
        if env_val:
            return env_val
        if name in tool_vars:
            return tool_vars[name]
        return match.group(0)

    return [pattern.sub(_replace, item) for item in items]


def cmd_shell_env(cfg: dict[str, Any]) -> None:
    tool_vars = cfg.get("toolVars") or {}
    planner_base = ["Read", "Grep", "Glob", "Write", "Edit"] + expand_tool_vars(
        cfg["roleTools"]["planner"], tool_vars
    )
    reviewer_base = [
        "Read",
        "Grep",
        "Glob",
        "Write",
        "Edit",
        "Bash(git diff *)",
        "Bash(git log *)",
        "Bash(git show *)",
    ] + expand_tool_vars(cfg["roleTools"]["reviewer"], tool_vars)

    kv = {
        "HARNESS_PROJECT_NAME": cfg["projectName"],
        "HARNESS_REPO": cfg["harness"]["repo"],
        "HARNESS_REF": cfg["harness"]["ref"],
        "HARNESS_REL_DIR": cfg["harnessRelDir"],
        "HARNESS_QA_TARGET": cfg["qa"]["target"],
        "HARNESS_QA_LANGUAGE": cfg["qa"]["language"],
        "HARNESS_REVIEW_PREFLIGHT": cfg["reviewPreflight"],
        "HARNESS_REVIEW_PREFLIGHT_VERIFICATIONS": " ".join(cfg["reviewPreflightWhenVerification"]),
        "HARNESS_REVIEW_LOCK_VERIFICATIONS": " ".join(cfg["reviewLockWhenVerification"]),
        "HARNESS_SLOT_ENV_SCRIPT": cfg["slotEnvScript"],
        "HARNESS_REVIEW_CONTEXT_SCRIPT": cfg["reviewContextScript"],
        "HARNESS_MAX_SLOTS": str(cfg["parallel"]["maxSlots"]),
        "HARNESS_WORKTREE_DIR": cfg["parallel"]["worktreeDir"],
        "HARNESS_TOKEN_BUDGET": str(cfg["tokenBudget"]),
        "HARNESS_STACK_RULES": " ".join(cfg["stackRules"]),
        "HARNESS_STACK_AUTOMATION": " ".join(cfg["stackAutomation"]),
        "HARNESS_PROJECT_RULES": " ".join(cfg["projectRules"]),
        "HARNESS_DEFAULT_PLANNER_TOOLS": ",".join(dedupe(planner_base)),
        "HARNESS_DEFAULT_REVIEWER_TOOLS": ",".join(dedupe(reviewer_base)),
    }
    for k, v in kv.items():
        print(f"{k}={shlex.quote(v)}")


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("Usage: harness-config.py <shell-env|json|verify-paths <role> [task_file]>", file=sys.stderr)
        return 2

    cfg = load_merged_config()
    cmd = argv[1]

    if cmd == "shell-env":
        cmd_shell_env(cfg)
        return 0
    if cmd == "json":
        print(json.dumps(cfg, indent=2))
        return 0
    if cmd == "verify-paths":
        if len(argv) < 3:
            print("Usage: harness-config.py verify-paths <role> [task_file]", file=sys.stderr)
            return 2
        role = argv[2]
        task_file = argv[3] if len(argv) >= 4 else ""
        paths = [line.rstrip("\r\n") for line in sys.stdin]
        bad = verify_paths(cfg, role, task_file, paths)
        if bad:
            print(f"error: {role} modified forbidden path(s):")
            for p in bad:
                print(p)
            return 1
        return 0

    print(f"Unknown command: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
