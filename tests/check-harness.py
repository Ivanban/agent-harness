#!/usr/bin/env python3
"""Self-check suite for agent-harness.

Verifies:
  1. bin/ and core/ remain strictly technology/stack-agnostic.
  2. All shell and Python scripts pass syntax checks.
  3. Stack-less projects (--stack none) run zero stack-specific checks.
  4. Stack packs (e.g. ios-swift) drive defaultProjectRules and toolVars from stack.json.
  5. Spec Arbiter, Spec Applier, sync.py, and run-plan.sh work end-to-end.

Usage:
    python3 tests/check-harness.py
"""

from __future__ import annotations

import fcntl
import json
import os
import pty
import py_compile
import re
import select
import shutil
import subprocess
import tempfile
import termios
import time
from pathlib import Path

HARNESS_ROOT = Path(__file__).resolve().parent.parent
ARBITER_PY = HARNESS_ROOT / "bin" / "arbiter.py"
CONFIG_PY = HARNESS_ROOT / "bin" / "harness-config.py"

FORBIDDEN_STACK_TERMS = re.compile(
    r"\b("
    r"xcode|xcodebuild|swift|swiftui|swiftlint|ios|uikit|cocoapods|sosumi|pbxproj|"
    r"renderpreview|withknownissue|"
    r"android|kotlin|gradle|gradlew|jetpack|"
    r"npm|pnpm|yarn|vitest|playwright|webpack|nextjs|"
    r"cargo|pytest|golangci"
    r")\b",
    re.IGNORECASE,
)


def run(
    cmd: list[str],
    cwd: Path,
    env: dict[str, str] | None = None,
    input_text: str | None = None,
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    res = subprocess.run(cmd, cwd=cwd, env=env, input=input_text, capture_output=True, text=True)
    if check and res.returncode != 0:
        raise AssertionError(
            f"Command failed ({res.returncode}): {' '.join(cmd)}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    return res


def test_core_is_stack_agnostic() -> None:
    leaks: list[str] = []
    for root_name in ("bin", "core"):
        base = HARNESS_ROOT / root_name
        for path in sorted(base.rglob("*")):
            if not path.is_file() or "__pycache__" in path.parts or path.suffix == ".pyc":
                continue
            rel = path.relative_to(HARNESS_ROOT)
            for lineno, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
                m = FORBIDDEN_STACK_TERMS.search(line)
                if m:
                    leaks.append(f"{rel}:{lineno}: found '{m.group(0)}' -> {line.strip()}")
    if leaks:
        raise AssertionError(
            "Stack-specific term(s) found in common bin/ or core/ files:\n  " + "\n  ".join(leaks)
        )
    print("PASS: test_core_is_stack_agnostic")


def test_syntax() -> None:
    for rel in ("core/scripts/run-plan.sh", "core/scripts/follow-log.sh"):
        run(["bash", "-n", str(HARNESS_ROOT / rel)], cwd=HARNESS_ROOT)
    for rel in (
        "bin/init.sh",
        "core/scripts/check.sh",
        "core/scripts/clean-run.sh",
        "stacks/ios-swift/templates/build.sh",
        "stacks/ios-swift/templates/test.sh",
    ):
        run(["sh", "-n", str(HARNESS_ROOT / rel)], cwd=HARNESS_ROOT)
    for py_file in sorted((HARNESS_ROOT / "bin").glob("*.py")):
        py_compile.compile(str(py_file), doraise=True)
    print("PASS: test_syntax")


def test_stack_none_isolation() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        run(["git", "init", "-q", "-b", "main"], cwd=tmp)
        run(["git", "config", "user.email", "test@example.com"], cwd=tmp)
        run(["git", "config", "user.name", "Test"], cwd=tmp)
        (tmp / ".harness").symlink_to(HARNESS_ROOT)

        run(["sh", str(tmp / ".harness" / "bin" / "init.sh"), "--stack", "none", "--name", "WebApp"], cwd=tmp)
        assert (tmp / "docs" / "project-rules.md").is_file()
        assert not (tmp / "docs" / "ios-rules.md").exists()

        run(["python3", str(tmp / ".harness" / "bin" / "sync.py"), "--check"], cwd=tmp)

        tester_md = (tmp / ".opencode" / "agents" / "tester.md").read_text(encoding="utf-8")
        assert "Verification: unit" in tester_md and "never function bodies" in tester_md, tester_md
        assert "Verification: ui-test" in tester_md and "view/UI files" in tester_md, tester_md
        assert "Verification: ui-test (<Suite>)" in tester_md and "--only <Suite>" in tester_md, tester_md

        spec_settings = json.loads((tmp / ".claude" / "spec-editor-settings.json").read_text(encoding="utf-8"))
        denies = spec_settings["permissions"]["deny"]
        assert denies == ["Bash(*)"], denies
        auto_settings = json.loads((tmp / ".claude" / "automation-settings.json").read_text(encoding="utf-8"))
        assert "Edit(/src/**)" in auto_settings["permissions"]["deny"]

        # doctor.py on a stack-less project must NOT check any iOS/Xcode tools
        doc = run(["python3", str(tmp / ".harness" / "bin" / "doctor.py")], cwd=tmp, check=False)
        combined = (doc.stdout + doc.stderr).lower()
        for forbidden in ("xcodebuild", "swiftlint", "sosumi", "xcode-integration", "swiftui"):
            assert forbidden not in combined, f"doctor.py leaked '{forbidden}' in --stack none project:\n{combined}"

        # harness-config.py verify-paths spec_editor
        env = dict(os.environ, HARNESS_PROJECT_ROOT=str(tmp))
        ok = run(
            ["python3", str(CONFIG_PY), "verify-paths", "spec_editor"],
            cwd=tmp,
            env=env,
            input_text="docs/spec/engine.md\nplanning/QUESTIONS.md\n",
            check=False,
        )
        assert ok.returncode == 0, ok.stdout + ok.stderr
        bad = run(
            ["python3", str(CONFIG_PY), "verify-paths", "spec_editor"],
            cwd=tmp,
            env=env,
            input_text="docs/spec/engine.md\nsrc/app.py\n",
            check=False,
        )
        assert bad.returncode == 1 and "src/app.py" in bad.stdout

    print("PASS: test_stack_none_isolation")


def test_ios_stack_pack() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        run(["git", "init", "-q", "-b", "main"], cwd=tmp)
        run(["git", "config", "user.email", "test@example.com"], cwd=tmp)
        run(["git", "config", "user.name", "Test"], cwd=tmp)
        (tmp / ".harness").symlink_to(HARNESS_ROOT)

        run(["sh", str(tmp / ".harness" / "bin" / "init.sh"), "--stack", "ios-swift", "--name", "SampleApp"], cwd=tmp)
        # defaultProjectRules from stacks/ios-swift/stack.json
        assert (tmp / "docs" / "ios-rules.md").is_file()
        run(["python3", str(tmp / ".harness" / "bin" / "sync.py"), "--check"], cwd=tmp)

        # Default toolVars expansion from stack.json
        env = dict(os.environ, HARNESS_PROJECT_ROOT=str(tmp))
        env.pop("XCODE_MCP", None)
        out_default = run(["python3", str(CONFIG_PY), "shell-env"], cwd=tmp, env=env).stdout
        assert "mcp__plugin_xcode-integration_xcode__RenderPreview" in out_default, out_default

        # Environment override of toolVars
        env["XCODE_MCP"] = "mcp__custom_xcode"
        out_override = run(["python3", str(CONFIG_PY), "shell-env"], cwd=tmp, env=env).stdout
        assert "mcp__custom_xcode__RenderPreview" in out_override, out_override

    print("PASS: test_ios_stack_pack")


def test_arbiter_py_unit() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        run(["git", "init", "-q", "-b", "main"], cwd=tmp)
        run(["git", "config", "user.email", "test@example.com"], cwd=tmp)
        run(["git", "config", "user.name", "Test"], cwd=tmp)

        q_file = tmp / "QUESTIONS.md"
        q_file.write_text(
            "# Open questions\n\n"
            "```md\n"
            "## Q000 — Example inside fence\n"
            "- **Severity:** blocking\n"
            "```\n\n"
            "## Q001 — Empty cart behavior\n"
            "- **Severity:** blocking\n"
            "- **Spec:** checkout.md (R7)\n"
            "- **Problem:** Unclear.\n\n"
            "## Q002 — Typo in rule title\n"
            "- **Severity:** wording\n"
            "- **Spec:** checkout.md (R3)\n"
            "- **Proposed wording:** Fix typo.\n\n"
            "## Q003 — Unlabelled question\n"
            "- **Problem:** Missing severity line should fail-safe to blocking.\n",
            encoding="utf-8",
        )

        lines = [
            ln
            for ln in run(["python3", str(ARBITER_PY), "list-questions", str(q_file), "--blocking"], cwd=tmp).stdout.splitlines()
            if ln
        ]
        assert lines == [
            "Q001\tblocking\tQ001 — Empty cart behavior",
            "Q003\tblocking\tQ003 — Unlabelled question",
        ], lines

        before = tmp / "before.txt"
        before.write_text(
            run(["python3", str(ARBITER_PY), "snapshot-questions", str(q_file)], cwd=tmp).stdout,
            encoding="utf-8",
        )
        with q_file.open("a", encoding="utf-8") as fh:
            fh.write("\n## Q004 — New blocking gap\n- **Severity:** blocking\n- **Problem:** Missing edge case.\n")
        assert (
            run(["python3", str(ARBITER_PY), "diff-questions", str(before), str(q_file)], cwd=tmp).stdout.strip()
            == "Q004\tQ004 — New blocking gap"
        )

        run(["python3", str(ARBITER_PY), "remove-question", str(q_file), "Q004 — New blocking gap"], cwd=tmp)
        assert (
            run(["python3", str(ARBITER_PY), "has-question", str(q_file), "Q004 — New blocking gap"], cwd=tmp, check=False).returncode
            == 1
        )

        # Verdict fail-safe without citation
        out_no_cite = tmp / "arbiter-nocite.md"
        out_no_cite.write_text("VERDICT: resolved\n\n## Question\nQ001\n", encoding="utf-8")
        assert run(["python3", str(ARBITER_PY), "verdict", str(out_no_cite)], cwd=tmp).stdout.strip() == "needs-human"

        # Tree snapshot / verify with dirty WIP
        (tmp / "src").mkdir()
        (tmp / "docs" / "spec").mkdir(parents=True)
        (tmp / "src" / "app.py").write_text("v1\n", encoding="utf-8")
        (tmp / "docs" / "spec" / "checkout.md").write_text("# Checkout\n", encoding="utf-8")
        run(["git", "add", "-A"], cwd=tmp)
        run(["git", "commit", "-q", "-m", "init"], cwd=tmp)

        (tmp / "src" / "app.py").write_text("v2_wip\n", encoding="utf-8")
        snap = tmp / "planning" / "run" / "snap.json"
        run(["python3", str(ARBITER_PY), "snapshot-tree", str(snap), "--allow", "docs/spec/**"], cwd=tmp)
        (tmp / "docs" / "spec" / "checkout.md").write_text("# Checkout\n- R1\n", encoding="utf-8")
        run(["python3", str(ARBITER_PY), "verify-tree", str(snap), "--allow", "docs/spec/**"], cwd=tmp)
        (tmp / "src" / "app.py").write_text("v3_tampered\n", encoding="utf-8")
        bad = run(["python3", str(ARBITER_PY), "verify-tree", str(snap), "--allow", "docs/spec/**"], cwd=tmp, check=False)
        assert bad.returncode == 1 and "src/app.py" in bad.stderr

    print("PASS: test_arbiter_py_unit")


def test_run_plan_end_to_end() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        fake_bin = tmp / "fakebin"
        fake_bin.mkdir()
        proj = tmp / "proj"
        proj.mkdir()

        run(["git", "init", "-q", "-b", "main"], cwd=proj)
        run(["git", "config", "user.email", "test@example.com"], cwd=proj)
        run(["git", "config", "user.name", "Test"], cwd=proj)
        (proj / ".harness").symlink_to(HARNESS_ROOT)
        run(["sh", str(proj / ".harness" / "bin" / "init.sh"), "--stack", "none", "--name", "SimApp"], cwd=proj)

        (proj / "scripts" / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj / "scripts" / "build.sh").chmod(0o755)
        (proj / "scripts" / "test.sh").chmod(0o755)
        (proj / "docs" / "spec" / "core.md").write_text("# Core\n\n- **R1. Greeting.** Print hello.\n", encoding="utf-8")
        (proj / "src").mkdir()
        (proj / "src" / "main.txt").write_text("init\n", encoding="utf-8")
        run(["git", "add", "-A"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Initial project"], cwd=proj)

        (proj / "planning" / "run").mkdir(parents=True, exist_ok=True)
        (proj / "planning" / "run" / "design-brief.md").write_text(
            "# Phase brief\n- Keep greeting lowercase 'hello' per R1.\n",
            encoding="utf-8",
        )
        assert run(["git", "status", "--porcelain"], cwd=proj).stdout.strip() == ""

        mock_claude = fake_bin / "claude"
        mock_claude.write_text(
            "#!/usr/bin/env python3\n"
            "import json, re, sys\n"
            "from pathlib import Path\n"
            "prompt = sys.argv[2] if len(sys.argv) > 2 and sys.argv[1] == '-p' else ' '.join(sys.argv[1:])\n"
            "if 'Act as the Planner' in prompt:\n"
            "    assert 'planning/run/design-brief.md' in prompt\n"
            "    marker = Path('planning/run/planner_calls')\n"
            "    n = int(marker.read_text()) if marker.exists() else 0\n"
            "    marker.write_text(str(n + 1))\n"
            "    Path('planning/PLAN.md').write_text('# Plan\\n\\n- 001\\n- 002\\n')\n"
            "    if n == 0:\n"
            "        q = Path('planning/QUESTIONS.md')\n"
            "        q.write_text(q.read_text() + '\\n## Q001 — Greeting casing\\n- **Severity:** blocking\\n- **Problem:** Casing?\\n')\n"
            "    else:\n"
            "        Path('planning/tasks/pending/001-greet.md').write_text('# 001 — Greet\\nVerification: build-only\\n\\n## Goal\\nGreet.\\n')\n"
            "        Path('planning/tasks/pending/002-second.md').write_text('# 002 — Second\\nVerification: build-only\\n\\n## Goal\\nSecond.\\n')\n"
            "    print(json.dumps({'type': 'result', 'result': 'planned'}))\n"
            "elif 'Act as the Spec Arbiter' in prompt:\n"
            "    if 'Q001' in prompt or 'Q002' in prompt:\n"
            "        res = 'VERDICT: resolved\\n\\n## Question\\nFalse blocker\\n\\n## Citation\\n`planning/run/design-brief.md`: lowercase hello.\\n\\n## Answer\\nUse lowercase hello.\\n'\n"
            "    else:\n"
            "        res = 'VERDICT: needs-human\\n\\n## Question\\nQ003 — Real product question\\n\\n## Context found\\nNot in spec.\\n\\n## Option 1: Add exclamation\\n**Summary:** Add !\\n'\n"
            "    print(json.dumps({'type': 'result', 'result': res}))\n"
            "elif 'Act as the Spec Applier' in prompt:\n"
            "    p = Path('docs/spec/core.md')\n"
            "    q = Path('planning/QUESTIONS.md')\n"
            "    txt = q.read_text()\n"
            "    if 'Severity: wording' in prompt:\n"
            "        p.write_text(p.read_text() + '\\n<!-- wording applied -->\\n')\n"
            "        q.write_text(txt.split('## Q004')[0].rstrip() + '\\n')\n"
            "    else:\n"
            "        p.write_text(p.read_text() + '\\n- **R2. Exclamation.** Add !.\\n')\n"
            "        before, rest = txt.split('## Q003', 1)\n"
            "        after = '## Q004' + rest.split('## Q004', 1)[1] if '## Q004' in rest else ''\n"
            "        q.write_text((before.rstrip() + '\\n\\n' + after).rstrip() + '\\n')\n"
            "    print(json.dumps({'type': 'result', 'result': 'applied'}))\n"
            "elif 'Act as the Reviewer' in prompt:\n"
            "    m = re.search(r'Write the review to ([^.]+\\.md)', prompt)\n"
            "    Path(m.group(1)).write_text('VERDICT: pass\\n\\n## Findings\\nNone.\\n\\n## Checked\\nAll ok.\\n')\n"
            "    print(json.dumps({'type': 'result', 'result': 'reviewed'}))\n",
            encoding="utf-8",
        )
        mock_claude.chmod(0o755)

        mock_oc = fake_bin / "opencode"
        mock_oc.write_text(
            "#!/usr/bin/env python3\n"
            "import re, sys\n"
            "from pathlib import Path\n"
            "prompt = sys.argv[-1]\n"
            "tf = Path(re.search(r'Run task (\\S+)', prompt).group(1))\n"
            "if '001-greet.md' in str(tf):\n"
            "    if 'Spec Arbiter answered your question' not in prompt:\n"
            "        Path('src/main.txt').write_text('wip_greeting\\n')\n"
            "        q = Path('planning/QUESTIONS.md')\n"
            "        q.write_text(q.read_text() + '\\n## Q002 — Casing in task 001\\n- **Severity:** blocking\\n- **Problem:** Casing?\\n')\n"
            "    else:\n"
            "        assert Path('src/main.txt').read_text() == 'wip_greeting\\n'\n"
            "        Path('src/main.txt').write_text('hello\\n')\n"
            "        tf.write_text(tf.read_text() + '\\n## Handover\\n- **Build**: ok\\n')\n"
            "elif '002-second.md' in str(tf):\n"
            "    q = Path('planning/QUESTIONS.md')\n"
            "    q.write_text(q.read_text() + '\\n## Q003 — Real product question\\n- **Severity:** blocking\\n- **Problem:** Need human.\\n')\n",
            encoding="utf-8",
        )
        mock_oc.chmod(0o755)

        env = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}")

        run(["scripts/run-plan.sh", "plan", "Core greeting"], cwd=proj, env=env)
        assert (proj / "planning" / "tasks" / "pending" / "001-greet.md").is_file()
        assert (proj / "planning" / "tasks" / "pending" / "002-second.md").is_file()

        res = subprocess.run(
            ["scripts/run-plan.sh", "execute"],
            cwd=proj,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            start_new_session=True,
        )
        assert res.returncode == 0, f"execute failed:\n{res.stdout}\n{res.stderr}"
        assert (proj / "planning" / "tasks" / "done" / "001-greet.md").is_file()
        assert (proj / "planning" / "tasks" / "pending" / "002-second.md").is_file()

        # Add a wording note and test interactive `scripts/run-plan.sh answer`
        q_path = proj / "planning" / "QUESTIONS.md"
        q_path.write_text(
            q_path.read_text(encoding="utf-8")
            + "\n## Q004 — Minor typo\n- **Severity:** wording\n- **Spec:** core.md (R1)\n- **Proposed wording:** Fix typo.\n",
            encoding="utf-8",
        )
        run(["git", "add", "planning/QUESTIONS.md"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Add wording note"], cwd=proj)

        master_fd, slave_fd = pty.openpty()

        def _attach_ctty() -> None:
            os.setsid()
            fcntl.ioctl(slave_fd, termios.TIOCSCTTY, 0)

        proc = subprocess.Popen(
            ["scripts/run-plan.sh", "answer"],
            cwd=proj,
            env=env,
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            preexec_fn=_attach_ctty,
        )
        os.close(slave_fd)
        buf = ""
        sent_opt = False
        sent_wording = False
        deadline = time.time() + 15
        while time.time() < deadline:
            rlist, _, _ = select.select([master_fd], [], [], 0.2)
            if rlist:
                try:
                    chunk = os.read(master_fd, 4096).decode("utf-8", errors="replace")
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
                if not sent_opt and "[1..1] apply option" in buf:
                    os.write(master_fd, b"1\n")
                    sent_opt = True
                if not sent_wording and "[a] apply all wording edits" in buf:
                    os.write(master_fd, b"a\n")
                    sent_wording = True
            if proc.poll() is not None:
                break
        os.close(master_fd)
        assert proc.wait(timeout=5) == 0, buf
        assert sent_opt and sent_wording, buf
        assert "R2. Exclamation." in (proj / "docs" / "spec" / "core.md").read_text(encoding="utf-8")
        assert "wording applied" in (proj / "docs" / "spec" / "core.md").read_text(encoding="utf-8")

        run(["git", "checkout", "-q", "main"], cwd=proj)
        run(["scripts/clean-run.sh"], cwd=proj, env=env)
        assert not (proj / "planning" / "run" / "arbiter").exists()
        assert not (proj / "planning" / "run" / "design-brief.md").exists()

    print("PASS: test_run_plan_end_to_end")


def test_vendored_update_lifecycle() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)

        # 1. Direct init from HARNESS_ROOT without pre-existing .harness symlink
        proj_init = tmp / "proj-init"
        proj_init.mkdir()
        run(["git", "init", "-q", "-b", "main"], cwd=proj_init)
        run(["git", "config", "user.email", "test@example.com"], cwd=proj_init)
        run(["git", "config", "user.name", "Test"], cwd=proj_init)

        run(["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "ios-swift", "--name", "InitApp"], cwd=proj_init)
        assert (proj_init / ".harness").is_dir() and not (proj_init / ".harness").is_symlink()
        assert not (proj_init / ".harness" / ".git").exists()
        assert not (proj_init / ".harness" / "tests").exists()
        assert (proj_init / ".harness" / "stacks" / "ios-swift" / "stack.json").is_file()
        assert (proj_init / "scripts" / "update-harness.sh").is_file()
        meta_init = json.loads((proj_init / ".harness" / ".vendored.json").read_text(encoding="utf-8"))
        assert meta_init["local"] is True
        assert meta_init["stacks"] == ["ios-swift"]
        run(["python3", str(proj_init / ".harness" / "bin" / "sync.py"), "--check"], cwd=proj_init)

        # scripts/check.sh warns on local=true but does NOT fail
        (proj_init / "scripts" / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj_init / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj_init / "scripts" / "build.sh").chmod(0o755)
        (proj_init / "scripts" / "test.sh").chmod(0o755)
        chk = run(["scripts/check.sh"], cwd=proj_init)
        assert "warning:" in chk.stdout

        # 2. Local upstream git repo with two stacks (alpha + beta) to verify active-stack filtering,
        #    remote fetch, integrity check, --export, --force, --ref/--pin, and --from.
        upstream = tmp / "upstream-harness"
        shutil.copytree(
            HARNESS_ROOT,
            upstream,
            ignore=shutil.ignore_patterns(".git", "__pycache__", "*.pyc"),
        )
        for sname in ("alpha", "beta"):
            sdir = upstream / "stacks" / sname
            sdir.mkdir(parents=True, exist_ok=True)
            (sdir / "stack.json").write_text(
                json.dumps({"schemaVersion": 1, "name": sname, "description": f"{sname} stack"}) + "\n",
                encoding="utf-8",
            )
            (sdir / "rules.md").write_text(f"# {sname} rules\n", encoding="utf-8")
        run(["git", "init", "-q", "-b", "main"], cwd=upstream)
        run(["git", "config", "user.email", "test@example.com"], cwd=upstream)
        run(["git", "config", "user.name", "Test"], cwd=upstream)
        run(["git", "add", "-A"], cwd=upstream)
        run(["git", "commit", "-q", "-m", "v1"], cwd=upstream)
        v1_sha = run(["git", "rev-parse", "HEAD"], cwd=upstream).stdout.strip()
        run(["git", "tag", "v1.0.0"], cwd=upstream)

        # Consumer project using only stack "alpha"
        proj = tmp / "consumer"
        proj.mkdir()
        run(["git", "init", "-q", "-b", "main"], cwd=proj)
        (proj / "harness.json").write_text(
            json.dumps(
                {
                    "schemaVersion": 1,
                    "projectName": "Consumer",
                    "harness": {"repo": str(upstream), "ref": "main"},
                    "stacks": ["alpha"],
                    "sourcePaths": ["src/**"],
                    "testPaths": ["tests/**"],
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )

        run(
            ["python3", str(upstream / "bin" / "update.py"), "--project", str(proj), "--no-doctor"],
            cwd=proj,
        )
        assert (proj / ".harness" / "stacks" / "alpha" / "stack.json").is_file()
        assert not (proj / ".harness" / "stacks" / "beta").exists()
        assert not (proj / ".harness" / "stacks" / "ios-swift").exists()
        meta = json.loads((proj / ".harness" / ".vendored.json").read_text(encoding="utf-8"))
        assert meta["commit"] == v1_sha
        assert meta["local"] is False
        assert meta["dirtySource"] is False

        ok_chk = run(["scripts/update-harness.sh", "--check"], cwd=proj)
        assert "ok: .harness matches .vendored.json" in ok_chk.stdout

        # Local edit detection + refusal to overwrite + --export + --force
        agents_in_harness = proj / ".harness" / "core" / "AGENTS.md"
        orig_agents = agents_in_harness.read_text(encoding="utf-8")
        agents_in_harness.write_text(orig_agents + "\n<!-- local tweak -->\n", encoding="utf-8")

        bad_chk = run(["scripts/update-harness.sh", "--check"], cwd=proj, check=False)
        assert bad_chk.returncode == 1 and "modified: .harness/core/AGENTS.md" in bad_chk.stdout

        refused = run(["scripts/update-harness.sh", "--no-doctor"], cwd=proj, check=False)
        assert refused.returncode == 1 and "unexported local edits" in refused.stderr

        run(["scripts/update-harness.sh", "--export", str(upstream)], cwd=proj)
        assert "<!-- local tweak -->" in (upstream / "core" / "AGENTS.md").read_text(encoding="utf-8")
        run(["git", "checkout", "--", "core/AGENTS.md"], cwd=upstream)

        run(["scripts/update-harness.sh", "--force", "--no-doctor"], cwd=proj)
        assert (proj / ".harness" / "core" / "AGENTS.md").read_text(encoding="utf-8") == orig_agents
        run(["scripts/update-harness.sh", "--check"], cwd=proj)

        # Advance upstream main and test --status + --ref v1.0.0 --pin
        (upstream / "core" / "AGENTS.md").write_text(orig_agents + "\n<!-- v2 -->\n", encoding="utf-8")
        run(["git", "add", "core/AGENTS.md"], cwd=upstream)
        run(["git", "commit", "-q", "-m", "v2"], cwd=upstream)

        st = run(["scripts/update-harness.sh", "--status"], cwd=proj).stdout
        assert "update available" in st, st

        run(["scripts/update-harness.sh", "--ref", "v1.0.0", "--pin", "--no-doctor"], cwd=proj)
        pinned_manifest = json.loads((proj / "harness.json").read_text(encoding="utf-8"))
        assert pinned_manifest["harness"]["ref"] == "v1.0.0"
        pinned_meta = json.loads((proj / ".harness" / ".vendored.json").read_text(encoding="utf-8"))
        assert pinned_meta["commit"] == v1_sha
        assert pinned_meta["ref"] == "v1.0.0"

        # --from dirty local checkout marks local=true, dirtySource=true
        (upstream / "core" / "AGENTS.md").write_text(orig_agents + "\n<!-- dirty -->\n", encoding="utf-8")
        run(["scripts/update-harness.sh", "--from", str(upstream), "--no-doctor"], cwd=proj)
        dirty_meta = json.loads((proj / ".harness" / ".vendored.json").read_text(encoding="utf-8"))
        assert dirty_meta["local"] is True and dirty_meta["dirtySource"] is True
        assert "<!-- dirty -->" in (proj / ".harness" / "core" / "AGENTS.md").read_text(encoding="utf-8")

    print("PASS: test_vendored_update_lifecycle")


def test_ui_test_suite_scoping() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        fake_bin = tmp / "fakebin"
        fake_bin.mkdir()
        proj = tmp / "proj"
        proj.mkdir()

        run(["git", "init", "-q", "-b", "main"], cwd=proj)
        run(["git", "config", "user.email", "test@example.com"], cwd=proj)
        run(["git", "config", "user.name", "Test"], cwd=proj)
        (proj / ".harness").symlink_to(HARNESS_ROOT)
        run(["sh", str(proj / ".harness" / "bin" / "init.sh"), "--stack", "none", "--name", "UiApp"], cwd=proj)

        (proj / "scripts" / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        ui_log = tmp / "ui-test-invocations.log"
        (proj / "scripts" / "ui-test.sh").write_text(
            f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{ui_log}"\nexit 0\n',
            encoding="utf-8",
        )
        for s in ("build.sh", "test.sh", "ui-test.sh"):
            (proj / "scripts" / s).chmod(0o755)
        (proj / "tests").mkdir(exist_ok=True)
        run(["git", "add", "-A"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Initial project"], cwd=proj)

        run(["git", "checkout", "-q", "-b", "auto/ui-scope"], cwd=proj)
        (proj / "planning" / "run").mkdir(parents=True, exist_ok=True)
        base_sha = run(["git", "rev-parse", "HEAD"], cwd=proj).stdout.strip()
        (proj / "planning" / "run" / "base-auto-ui-scope").write_text(base_sha + "\n", encoding="utf-8")
        (proj / "planning" / "PLAN.md").write_text("# Plan\n\n- 001\n- 002\n", encoding="utf-8")
        (proj / "planning" / "tasks" / "pending" / "001-scoped-ui.md").write_text(
            "# 001 — Scoped UI test\nRole: Tester\nVerification: ui-test (TimerFlowUITests)\n\n## Goal\nTest timer flow.\n",
            encoding="utf-8",
        )
        (proj / "planning" / "tasks" / "pending" / "002-bare-ui.md").write_text(
            "# 002 — Bare UI test\nRole: Tester\nVerification: ui-test\n\n## Goal\nTest all flows.\n",
            encoding="utf-8",
        )
        run(["git", "add", "-A"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Add UI tasks"], cwd=proj)

        mock_oc = fake_bin / "opencode"
        mock_oc.write_text(
            "#!/usr/bin/env python3\n"
            "import re, sys\n"
            "from pathlib import Path\n"
            "prompt = sys.argv[-1]\n"
            "tf = Path(re.search(r'Run task (\\S+)', prompt).group(1))\n"
            "tf.write_text(tf.read_text() + '\\n## Handover\\n- **Build**: ok\\n')\n",
            encoding="utf-8",
        )
        mock_oc.chmod(0o755)

        mock_claude = fake_bin / "claude"
        mock_claude.write_text(
            "#!/usr/bin/env python3\n"
            "import json, re, sys\n"
            "from pathlib import Path\n"
            "prompt = sys.argv[2] if len(sys.argv) > 2 and sys.argv[1] == '-p' else ' '.join(sys.argv[1:])\n"
            "m = re.search(r'Write the review to ([^.]+\\.md)', prompt)\n"
            "Path(m.group(1)).write_text('VERDICT: pass\\n\\n## Findings\\nNone.\\n\\n## Checked\\nAll ok.\\n')\n"
            "print(json.dumps({'type': 'result', 'result': 'reviewed'}))\n",
            encoding="utf-8",
        )
        mock_claude.chmod(0o755)

        env = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}")
        res = subprocess.run(
            ["scripts/run-plan.sh", "execute"],
            cwd=proj,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            start_new_session=True,
        )
        assert res.returncode == 0, f"execute failed:\n{res.stdout}\n{res.stderr}"
        invocations = ui_log.read_text(encoding="utf-8").splitlines()
        assert invocations == [
            "--only TimerFlowUITests",  # Task 001: scoped Verification: ui-test (TimerFlowUITests)
            "",                         # Task 002: bare Verification: ui-test
            "",                         # Review gate: always runs full scripts/ui-test.sh
        ], invocations

    print("PASS: test_ui_test_suite_scoping")


def test_ios_templates() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        fake_bin = tmp / "fakebin"
        fake_bin.mkdir()
        proj = tmp / "proj"
        (proj / "scripts").mkdir(parents=True)
        (proj / "Packages" / "MyAppCore").mkdir(parents=True)

        shutil.copy2(HARNESS_ROOT / "stacks" / "ios-swift" / "templates" / "build.sh", proj / "scripts" / "build.sh")
        shutil.copy2(HARNESS_ROOT / "stacks" / "ios-swift" / "templates" / "test.sh", proj / "scripts" / "test.sh")
        (proj / "scripts" / "build.sh").chmod(0o755)
        (proj / "scripts" / "test.sh").chmod(0o755)

        xb_log = tmp / "xcodebuild.log"
        mock_xb = fake_bin / "xcodebuild"
        mock_xb.write_text(
            f"#!/usr/bin/env python3\nimport json, sys\nwith open({str(xb_log)!r}, 'a') as f:\n    f.write(json.dumps(sys.argv[1:]) + '\\n')\n",
            encoding="utf-8",
        )
        mock_xb.chmod(0o755)

        simctl_payload = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                    {"udid": "UDID-27-2-PRO", "name": "iPhone 17 Pro", "isAvailable": True, "state": "Shutdown"},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-27-3": [
                    {"udid": "UDID-27-3-BASE", "name": "iPhone 17", "isAvailable": True, "state": "Shutdown"},
                    {"udid": "UDID-27-3-PRO", "name": "iPhone 17 Pro", "isAvailable": True, "state": "Shutdown"},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-4": [
                    {"udid": "UDID-26-4-PRO", "name": "iPhone 17 Pro", "isAvailable": True, "state": "Booted"},
                ],
            }
        }
        mock_xcrun = fake_bin / "xcrun"
        mock_xcrun.write_text(
            f"#!/usr/bin/env python3\nimport json, sys\nassert sys.argv[1:] == ['simctl', 'list', 'devices', 'available', '-j'], sys.argv\nprint({json.dumps(json.dumps(simctl_payload))})\n",
            encoding="utf-8",
        )
        mock_xcrun.chmod(0o755)

        env = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}")
        build_out = run(["scripts/build.sh"], cwd=proj, env=env).stdout
        assert "ok: build succeeded" in build_out, build_out

        test_out = run(["scripts/test.sh"], cwd=proj, env=env).stdout
        assert "iPhone 17 Pro" in test_out and "27.3" in test_out and "UDID-27-3-PRO" in test_out, test_out

        xb_calls = [json.loads(line) for line in xb_log.read_text(encoding="utf-8").splitlines()]
        assert len(xb_calls) == 2, xb_calls
        dest_idx = xb_calls[1].index("-destination")
        assert xb_calls[1][dest_idx + 1] == "platform=iOS Simulator,id=UDID-27-3-PRO", xb_calls[1]

    print("PASS: test_ios_templates")


def main() -> int:
    test_core_is_stack_agnostic()
    test_syntax()
    test_stack_none_isolation()
    test_ios_stack_pack()
    test_arbiter_py_unit()
    test_vendored_update_lifecycle()
    test_run_plan_end_to_end()
    test_ui_test_suite_scoping()
    test_ios_templates()
    print("\nALL HARNESS CHECKS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
