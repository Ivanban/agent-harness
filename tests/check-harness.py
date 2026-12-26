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
        "stacks/ios-swift/scripts/slot-env.sh",
        "stacks/ios-swift/scripts/review-context.sh",
        "stacks/ios-swift/scripts/swiftlint.sh",
        "stacks/ios-swift/templates/build.sh",
        "stacks/ios-swift/templates/test.sh",
        "stacks/android-kotlin/scripts/lint-guards.sh",
        "stacks/android-kotlin/templates/build.sh",
        "stacks/android-kotlin/templates/test.sh",
        "stacks/android-kotlin/templates/ui-test.sh",
        "stacks/web-ts/scripts/lint-guards.sh",
        "stacks/web-ts/templates/build.sh",
        "stacks/web-ts/templates/test.sh",
        "stacks/web-ts/templates/ui-test.sh",
    ):
        run(["sh", "-n", str(HARNESS_ROOT / rel)], cwd=HARNESS_ROOT)
    for py_file in sorted((HARNESS_ROOT / "bin").glob("*.py")):
        py_compile.compile(str(py_file), doraise=True)
    for py_file in sorted((HARNESS_ROOT / "stacks").glob("*/scripts/*.py")):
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
        # Testers only compile their tests: the script runs them.
        assert "Never run tests." in tester_md and "scripts/ui-test.sh --build-only" in tester_md, tester_md
        deny = tester_md.index('resource: "*scripts/ui-test.sh*"\n    effect: deny')
        allow = tester_md.index('resource: "*scripts/ui-test.sh --build-only*"\n    effect: allow')
        assert deny < allow, tester_md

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

        # Context size budget stays green with AGENTS.md + CLAUDE.md + ios-swift/rules.md + docs/ios-rules.md
        (tmp / "scripts" / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (tmp / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (tmp / "scripts" / "build.sh").chmod(0o755)
        (tmp / "scripts" / "test.sh").chmod(0o755)
        chk = run(["scripts/check.sh"], cwd=tmp).stdout
        assert "ok: AGENTS.md CLAUDE.md" in chk and "of 4000 tokens" in chk, chk
        assert "warning: AGENTS.md" not in chk, chk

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


def test_android_stack_pack() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        run(["git", "init", "-q", "-b", "main"], cwd=tmp)
        run(["git", "config", "user.email", "test@example.com"], cwd=tmp)
        run(["git", "config", "user.name", "Test"], cwd=tmp)

        run(["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "android-kotlin", "--name", "AndroidApp"], cwd=tmp)

        # Active stack vendoring: android-kotlin only, never ios-swift
        assert (tmp / ".harness" / "stacks" / "android-kotlin" / "stack.json").is_file()
        assert not (tmp / ".harness" / "stacks" / "ios-swift").exists()
        assert (tmp / "docs" / "android-rules.md").is_file()
        assert (tmp / "scripts" / "build.sh").is_file()
        assert (tmp / "scripts" / "test.sh").is_file()
        assert (tmp / "scripts" / "ui-test.sh").is_file()
        assert os.access(tmp / "scripts" / "ui-test.sh", os.X_OK)

        run(["python3", str(tmp / ".harness" / "bin" / "sync.py"), "--check"], cwd=tmp)

        # Regression test: OpenCode glob normalization for **/src/test/** and **/src/androidTest/**
        tester_md = (tmp / ".opencode" / "agents" / "tester.md").read_text(encoding="utf-8")
        assert 'resource: "*src/test/*"' in tester_md, tester_md
        assert 'resource: "*src/androidTest/*"' in tester_md, tester_md
        assert "**" not in tester_md, tester_md

        # Context7 MCP configured cleanly
        mcp_doc = json.loads((tmp / ".mcp.json").read_text(encoding="utf-8"))
        assert "context7" in mcp_doc["mcpServers"], mcp_doc
        oc_doc = json.loads((tmp / "opencode.json").read_text(encoding="utf-8"))
        assert "context7" in oc_doc["mcp"]["servers"], oc_doc

        # Default and overridden toolVars expansion
        env = dict(os.environ, HARNESS_PROJECT_ROOT=str(tmp))
        env.pop("CONTEXT7_MCP", None)
        out_default = run(["python3", str(tmp / ".harness" / "bin" / "harness-config.py"), "shell-env"], cwd=tmp, env=env).stdout
        assert "mcp__context7" in out_default, out_default
        assert "HARNESS_REVIEW_PREFLIGHT=''" in out_default, out_default

        env["CONTEXT7_MCP"] = "mcp__custom_ctx7"
        out_override = run(["python3", str(tmp / ".harness" / "bin" / "harness-config.py"), "shell-env"], cwd=tmp, env=env).stdout
        assert "mcp__custom_ctx7" in out_override, out_override

        # Role path boundaries on multi-module Android paths
        cfg_bin = tmp / ".harness" / "bin" / "harness-config.py"
        ok_exec = run(
            ["python3", str(cfg_bin), "verify-paths", "executor"],
            cwd=tmp,
            env=env,
            input_text="app/src/main/kotlin/com/example/App.kt\ncore/domain/src/main/kotlin/Model.kt\n",
            check=False,
        )
        assert ok_exec.returncode == 0, ok_exec.stdout + ok_exec.stderr

        bad_exec = run(
            ["python3", str(cfg_bin), "verify-paths", "executor"],
            cwd=tmp,
            env=env,
            input_text="gradle/libs.versions.toml\napp/build.gradle.kts\napp/src/main/AndroidManifest.xml\n",
            check=False,
        )
        assert bad_exec.returncode == 1
        for p in ("gradle/libs.versions.toml", "app/build.gradle.kts", "app/src/main/AndroidManifest.xml"):
            assert p in bad_exec.stdout, bad_exec.stdout

        ok_tester = run(
            ["python3", str(cfg_bin), "verify-paths", "tester", "planning/tasks/pending/002-tests.md"],
            cwd=tmp,
            env=env,
            input_text="app/src/test/kotlin/HomeUiTest.kt\ncore/domain/src/test/kotlin/ModelTest.kt\napp/src/androidTest/kotlin/DeviceTest.kt\n",
            check=False,
        )
        assert ok_tester.returncode == 0, ok_tester.stdout + ok_tester.stderr

        bad_tester = run(
            ["python3", str(cfg_bin), "verify-paths", "tester", "planning/tasks/pending/002-tests.md"],
            cwd=tmp,
            env=env,
            input_text="app/src/main/kotlin/HomeScreen.kt\n",
            check=False,
        )
        assert bad_tester.returncode == 1 and "app/src/main/kotlin/HomeScreen.kt" in bad_tester.stdout

        # doctor.py checks java & optional ui-test.sh and leaks zero iOS/Xcode tools
        doc = run(["python3", str(tmp / ".harness" / "bin" / "doctor.py")], cwd=tmp, check=False)
        combined = (doc.stdout + doc.stderr).lower()
        assert "scripts/ui-test.sh" in combined, combined
        assert "java" in combined, combined
        for forbidden in ("xcodebuild", "swiftlint", "sosumi", "xcode-integration", "swiftui"):
            assert forbidden not in combined, f"doctor.py leaked '{forbidden}' in android-kotlin project:\n{combined}"

    print("PASS: test_android_stack_pack")


def test_android_templates_and_guards() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        fake_bin = tmp / "fakebin"
        fake_bin.mkdir()
        proj = tmp / "proj"
        (proj / "scripts").mkdir(parents=True)
        (proj / "app" / "src" / "main" / "kotlin").mkdir(parents=True)
        (proj / "app" / "src" / "test" / "kotlin").mkdir(parents=True)
        (proj / ".harness").symlink_to(HARNESS_ROOT)

        for name in ("build.sh", "test.sh", "ui-test.sh"):
            dst = proj / "scripts" / name
            shutil.copy2(HARNESS_ROOT / "stacks" / "android-kotlin" / "templates" / name, dst)
            dst.chmod(0o755)

        gradle_log = tmp / "gradlew.log"
        gradlew = proj / "gradlew"
        gradlew.write_text(
            f"#!/usr/bin/env python3\nimport json, sys\nwith open({str(gradle_log)!r}, 'a') as f:\n    f.write(json.dumps(sys.argv[1:]) + '\\n')\n",
            encoding="utf-8",
        )
        gradlew.chmod(0o755)

        mock_java = fake_bin / "java"
        mock_java.write_text("#!/bin/sh\necho 'openjdk version \"21.0.4\"' >&2\n", encoding="utf-8")
        mock_java.chmod(0o755)

        mock_adb = fake_bin / "adb"
        mock_adb.write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = \"devices\" ]; then\n"
            "  printf 'List of devices attached\\nemulator-5554\\tdevice\\n'\n"
            "elif [ \"$1\" = \"-s\" ] && [ \"$4\" = \"getprop\" ]; then\n"
            "  case \"$5\" in\n"
            "    ro.product.model) echo 'Pixel 9' ;;\n"
            "    ro.build.version.sdk) echo '35' ;;\n"
            "  esac\n"
            "fi\n",
            encoding="utf-8",
        )
        mock_adb.chmod(0o755)

        env = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}")

        # Clean Kotlin file passes build + lint-guards
        main_kt = proj / "app" / "src" / "main" / "kotlin" / "App.kt"
        main_kt.write_text("package com.example\n\nfun greet(): String = \"hi\"\n", encoding="utf-8")
        # Suppressions in src/test are ignored by lint-guards (only src/main is scanned)
        (proj / "app" / "src" / "test" / "kotlin" / "AppTest.kt").write_text(
            "@Suppress(\"MagicNumber\")\nclass AppTest\n",
            encoding="utf-8",
        )

        build_out = run(["scripts/build.sh"], cwd=proj, env=env).stdout
        assert "ok: build succeeded" in build_out, build_out

        # lint-guards catches @Suppress, @SuppressLint, ktlint-disable, GlobalScope in src/main
        main_kt.write_text(
            "@Suppress(\"MagicNumber\")\n@SuppressLint(\"Unused\")\n// ktlint-disable\nval x = GlobalScope\n",
            encoding="utf-8",
        )
        bad_build = run(["scripts/build.sh"], cwd=proj, env=env, check=False)
        assert bad_build.returncode != 0
        for expected in ("ktlint-disable", "@SuppressLint", "@Suppress", "GlobalScope"):
            assert expected in bad_build.stdout, bad_build.stdout

        # Restore clean file and test test.sh + ui-test.sh modes
        main_kt.write_text("package com.example\n\nfun greet(): String = \"hi\"\n", encoding="utf-8")
        gradle_log.unlink()

        run(["scripts/test.sh"], cwd=proj, env=env)
        run(["scripts/test.sh", "--build-only"], cwd=proj, env=env)
        run(["scripts/ui-test.sh"], cwd=proj, env=env)
        run(["scripts/ui-test.sh", "--only", "HomeUiTest"], cwd=proj, env=env)
        inst_out = run(
            ["scripts/ui-test.sh", "--instrumented", "--only", "HomeUiTest"],
            cwd=proj,
            env=dict(env, UI_TEST_RUNNER_PACKAGE="com.example.ui"),
        ).stdout
        assert "Pixel 9" in inst_out and "API 35" in inst_out, inst_out

        calls = [json.loads(line) for line in gradle_log.read_text(encoding="utf-8").splitlines()]
        assert calls == [
            ["testDebugUnitTest", "--console=plain"],
            ["compileDebugUnitTestKotlin", "--console=plain"],
            ["testDebugUnitTest", "--tests", "*UiTest*", "--console=plain"],
            ["testDebugUnitTest", "--tests", "*HomeUiTest*", "--console=plain"],
            [
                "connectedDebugAndroidTest",
                "-Pandroid.testInstrumentationRunnerArguments.class=com.example.ui.HomeUiTest",
                "--console=plain",
            ],
        ], calls

    print("PASS: test_android_templates_and_guards")


def test_web_ts_stack_pack() -> None:
    stack_manifest = json.loads((HARNESS_ROOT / "stacks" / "web-ts" / "stack.json").read_text(encoding="utf-8"))
    assert stack_manifest["schemaVersion"] == 1
    assert stack_manifest["name"] == "web-ts"
    assert stack_manifest["defaultProjectRules"] == "docs/web-rules.md"
    assert stack_manifest["reviewPreflight"] == ""
    assert "package.json" in stack_manifest["defaultProtectedPaths"]
    assert "next.config.*" in stack_manifest["defaultAskPaths"]
    assert "bun test *" in stack_manifest["defaultDeniedShellCommands"]
    assert "context7" in stack_manifest["mcpServers"]
    assert stack_manifest["skills"]["strategy"] == "external"
    rec_skills = [s["name"] for s in stack_manifest["skills"]["recommended"]]
    opt_skills = [s["name"] for s in stack_manifest["skills"]["optional"]]
    assert rec_skills == ["web-design-guidelines", "vercel-composition-patterns"], rec_skills
    assert opt_skills == ["react-best-practices"], opt_skills
    assert [p["name"] for p in stack_manifest["prerequisites"]] == ["bun", "node"]
    assert stack_manifest["toolVars"] == {"CONTEXT7_MCP": "mcp__context7"}
    assert stack_manifest["roleTools"] == {
        "planner": ["${CONTEXT7_MCP}"],
        "reviewer": ["${CONTEXT7_MCP}"],
    }

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        run(["git", "init", "-q", "-b", "main"], cwd=tmp)
        run(["git", "config", "user.email", "test@example.com"], cwd=tmp)
        run(["git", "config", "user.name", "Test"], cwd=tmp)

        run(["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "web-ts", "--name", "WebApp"], cwd=tmp)

        # Active stack vendoring: web-ts only, never ios-swift or android-kotlin
        assert (tmp / ".harness" / "stacks" / "web-ts" / "stack.json").is_file()
        assert not (tmp / ".harness" / "stacks" / "ios-swift").exists()
        assert not (tmp / ".harness" / "stacks" / "android-kotlin").exists()
        assert (tmp / "docs" / "web-rules.md").is_file()
        for script_name in ("build.sh", "test.sh", "ui-test.sh"):
            script_path = tmp / "scripts" / script_name
            assert script_path.is_file(), script_name
            assert os.access(script_path, os.X_OK), script_name

        run(["python3", str(tmp / ".harness" / "bin" / "sync.py"), "--check"], cwd=tmp)

        # Context size budget stays comfortably under 4,000 tokens (including a realistic project docs/web-rules.md)
        (tmp / "docs" / "web-rules.md").write_text(
            "# WebApp web rules\n\n" + ("- Concise project rule line.\n" * 60),
            encoding="utf-8",
        )
        (tmp / "scripts" / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (tmp / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (tmp / "scripts" / "build.sh").chmod(0o755)
        (tmp / "scripts" / "test.sh").chmod(0o755)
        chk = run(["scripts/check.sh"], cwd=tmp).stdout
        assert "ok: AGENTS.md CLAUDE.md" in chk and "of 4000 tokens" in chk, chk
        assert "warning: AGENTS.md" not in chk, chk

        # Context7 MCP configured cleanly
        mcp_doc = json.loads((tmp / ".mcp.json").read_text(encoding="utf-8"))
        assert "context7" in mcp_doc["mcpServers"], mcp_doc
        oc_doc = json.loads((tmp / "opencode.json").read_text(encoding="utf-8"))
        assert "context7" in oc_doc["mcp"]["servers"], oc_doc

        # Default and overridden toolVars expansion
        env = dict(os.environ, HARNESS_PROJECT_ROOT=str(tmp))
        env.pop("CONTEXT7_MCP", None)
        cfg_bin = tmp / ".harness" / "bin" / "harness-config.py"
        out_default = run(["python3", str(cfg_bin), "shell-env"], cwd=tmp, env=env).stdout
        assert "mcp__context7" in out_default, out_default
        assert "HARNESS_REVIEW_PREFLIGHT=''" in out_default, out_default

        env["CONTEXT7_MCP"] = "mcp__custom_ctx7"
        out_override = run(["python3", str(cfg_bin), "shell-env"], cwd=tmp, env=env).stdout
        assert "mcp__custom_ctx7" in out_override, out_override

        # Role path boundaries on Next.js / TypeScript web paths
        ok_exec = run(
            ["python3", str(cfg_bin), "verify-paths", "executor"],
            cwd=tmp,
            env=env,
            input_text="src/app/page.tsx\nsrc/lib/format.ts\nsrc/components/Card.tsx\n",
            check=False,
        )
        assert ok_exec.returncode == 0, ok_exec.stdout + ok_exec.stderr

        bad_exec = run(
            ["python3", str(cfg_bin), "verify-paths", "executor"],
            cwd=tmp,
            env=env,
            input_text="package.json\nbun.lock\ntsconfig.json\nnext.config.ts\neslint.config.mjs\ncomponents.json\n",
            check=False,
        )
        assert bad_exec.returncode == 1
        for p in ("package.json", "bun.lock", "tsconfig.json", "next.config.ts", "eslint.config.mjs", "components.json"):
            assert p in bad_exec.stdout, bad_exec.stdout

        ok_tester = run(
            ["python3", str(cfg_bin), "verify-paths", "tester", "planning/tasks/pending/002-tests.md"],
            cwd=tmp,
            env=env,
            input_text="src/lib/__tests__/format.test.ts\nsrc/lib/slug.test.ts\nsrc/components/Card.test.tsx\n",
            check=False,
        )
        assert ok_tester.returncode == 0, ok_tester.stdout + ok_tester.stderr

        bad_tester = run(
            ["python3", str(cfg_bin), "verify-paths", "tester", "planning/tasks/pending/002-tests.md"],
            cwd=tmp,
            env=env,
            input_text="src/app/page.tsx\n",
            check=False,
        )
        assert bad_tester.returncode == 1 and "src/app/page.tsx" in bad_tester.stdout

        # doctor.py checks bun, node & optional ui-test.sh and leaks zero iOS/Android tools
        doc = run(["python3", str(tmp / ".harness" / "bin" / "doctor.py")], cwd=tmp, check=False)
        combined = (doc.stdout + doc.stderr).lower()
        assert "scripts/ui-test.sh" in combined, combined
        assert "bun" in combined and "node" in combined, combined
        for forbidden in ("xcodebuild", "swiftlint", "sosumi", "gradlew", "robolectric"):
            assert forbidden not in combined, f"doctor.py leaked '{forbidden}' in web-ts project:\n{combined}"

    print("PASS: test_web_ts_stack_pack")


def test_web_ts_templates_and_guards() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        fake_bun_bin = tmp / ".bun" / "bin"
        fake_bun_bin.mkdir(parents=True)
        proj = tmp / "proj"
        (proj / "scripts").mkdir(parents=True)
        (proj / "src" / "app" / "items" / "[id]").mkdir(parents=True)
        (proj / "src" / "components").mkdir(parents=True)
        (proj / "src" / "lib" / "__tests__").mkdir(parents=True)
        (proj / "src" / "ingest").mkdir(parents=True)
        (proj / ".harness").symlink_to(HARNESS_ROOT)

        run(["git", "init", "-q", "-b", "main"], cwd=proj)
        run(["git", "config", "user.email", "test@example.com"], cwd=proj)
        run(["git", "config", "user.name", "Test"], cwd=proj)

        for name in ("build.sh", "test.sh", "ui-test.sh"):
            dst = proj / "scripts" / name
            shutil.copy2(HARNESS_ROOT / "stacks" / "web-ts" / "templates" / name, dst)
            dst.chmod(0o755)

        bun_log = tmp / "bun.log"
        mock_bun = fake_bun_bin / "bun"
        mock_bun.write_text(
            "#!/usr/bin/env python3\n"
            "import json, sys\n"
            "if sys.argv[1:] == ['--version']:\n"
            "    print('1.2.0')\n"
            "    raise SystemExit(0)\n"
            f"with open({str(bun_log)!r}, 'a') as f:\n"
            "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n",
            encoding="utf-8",
        )
        mock_bun.chmod(0o755)

        # Place mock bun solely in $HOME/.bun/bin so templates are verified to add it to PATH.
        env = dict(os.environ, HOME=str(tmp))

        # Clean production files (including Next.js [id] dynamic route, NEXT_PUBLIC_ env, CLI console.log in src/ingest/)
        page_tsx = proj / "src" / "app" / "items" / "[id]" / "page.tsx"
        page_tsx.write_text("export default function ItemPage() { return <main>Item</main>; }\n", encoding="utf-8")
        card_tsx = proj / "src" / "components" / "Card.tsx"
        card_tsx.write_text(
            "export const apiUrl = process.env.NEXT_PUBLIC_API_URL ?? '';\n"
            "export function Card() { return <section>{apiUrl}</section>; }\n",
            encoding="utf-8",
        )
        ingest_ts = proj / "src" / "ingest" / "run.ts"
        ingest_ts.write_text("console.log('ingested 42 records');\n", encoding="utf-8")

        # Suppressions and debug logs in test files must be ignored by lint-guards.sh
        (proj / "src" / "lib" / "__tests__" / "helper.ts").write_text(
            "// eslint-disable-next-line\n// @ts-ignore\n// @ts-nocheck\nconst h = 'dangerouslySetInnerHTML';\n",
            encoding="utf-8",
        )
        (proj / "src" / "components" / "Card.test.tsx").write_text(
            "// eslint-disable\nconsole.log(process.env.SECRET_KEY);\n",
            encoding="utf-8",
        )
        (proj / "src" / "components" / "Card.spec.tsx").write_text(
            "// @ts-ignore\nconsole.log(process.env.DATABASE_URL);\n",
            encoding="utf-8",
        )

        build_out = run(["scripts/build.sh"], cwd=proj, env=env).stdout
        assert "ok: build succeeded" in build_out, build_out

        # lint-guards catches eslint-disable, @ts-ignore, @ts-nocheck, dangerouslySetInnerHTML,
        # console.log( in src/app/ and src/components/, and non-NEXT_PUBLIC_ process.env. in src/components/
        page_tsx.write_text(
            "// eslint-disable-next-line\n"
            "// @ts-ignore\n"
            "console.log('debug');\n",
            encoding="utf-8",
        )
        card_tsx.write_text(
            "// @ts-nocheck\n"
            "const bad = { dangerouslySetInnerHTML: { __html: '<b/>' } };\n"
            "console.log('card');\n"
            "const okAndBad = process.env.NEXT_PUBLIC_URL ?? process.env.DATABASE_URL;\n",
            encoding="utf-8",
        )
        bad_build = run(["scripts/build.sh"], cwd=proj, env=env, check=False)
        assert bad_build.returncode != 0
        for expected in (
            "eslint-disable",
            "@ts-ignore",
            "dangerouslySetInnerHTML",
            "console.log()",
            "NEXT_PUBLIC_",
        ):
            assert expected in bad_build.stdout, bad_build.stdout
        assert "src/app/items/[id]/page.tsx:1: error:" in bad_build.stdout, bad_build.stdout
        assert "src/app/items/[id]/page.tsx:3: error:" in bad_build.stdout, bad_build.stdout
        assert "src/components/Card.tsx:4: error:" in bad_build.stdout, bad_build.stdout

        # Restore clean files
        page_tsx.write_text("export default function ItemPage() { return <main>Item</main>; }\n", encoding="utf-8")
        card_tsx.write_text(
            "export const apiUrl = process.env.NEXT_PUBLIC_API_URL ?? '';\n"
            "export function Card() { return <section>{apiUrl}</section>; }\n",
            encoding="utf-8",
        )
        bun_log.unlink()

        # test.sh modes
        run(["scripts/test.sh"], cwd=proj, env=env)
        run(["scripts/test.sh", "--build-only"], cwd=proj, env=env)

        # ui-test.sh exits 0 cleanly when no Playwright config exists yet
        skip_no_pw = run(["scripts/ui-test.sh"], cwd=proj, env=env).stdout
        assert "Skipping UI tests" in skip_no_pw, skip_no_pw

        # Add Playwright config + spec and test --build-only, --only, --changed, and full run
        (proj / "playwright.config.ts").write_text("export default { testDir: './e2e' };\n", encoding="utf-8")
        (proj / "e2e").mkdir()
        (proj / "e2e" / "home.spec.ts").write_text("export {};\n", encoding="utf-8")
        (proj / "src" / "lib" / "math.ts").write_text("export const add = (a: number, b: number) => a + b;\n", encoding="utf-8")
        run(["git", "add", "-A"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Initial web app"], cwd=proj)
        base_sha = run(["git", "rev-parse", "HEAD"], cwd=proj).stdout.strip()

        # Non-UI change skips under --changed
        (proj / "src" / "lib" / "math.ts").write_text("export const add = (a: number, b: number) => a + b + 0;\n", encoding="utf-8")
        run(["git", "add", "src/lib/math.ts"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Pure lib tweak"], cwd=proj)
        skip_changed = run(["scripts/ui-test.sh", "--changed", base_sha], cwd=proj, env=env).stdout
        assert "Skipping UI tests" in skip_changed, skip_changed

        # UI change triggers Playwright under --changed
        card_tsx.write_text(
            "export const apiUrl = process.env.NEXT_PUBLIC_API_URL ?? '';\n"
            "export function Card() { return <article>{apiUrl}</article>; }\n",
            encoding="utf-8",
        )
        run(["git", "add", "src/components/Card.tsx"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Update Card UI"], cwd=proj)

        run(["scripts/ui-test.sh", "--changed", base_sha], cwd=proj, env=env)
        run(["scripts/ui-test.sh", "--build-only"], cwd=proj, env=env)
        run(["scripts/ui-test.sh", "--only", "Home,Search"], cwd=proj, env=env)
        run(["scripts/ui-test.sh"], cwd=proj, env=env)

        calls = [json.loads(line) for line in bun_log.read_text(encoding="utf-8").splitlines()]
        assert calls == [
            ["test"],
            ["run", "typecheck"],
            ["x", "playwright", "test"],
            ["run", "typecheck"],
            ["x", "playwright", "test", "Home", "Search"],
            ["x", "playwright", "test"],
        ], calls

    print("PASS: test_web_ts_templates_and_guards")


def test_multi_stack_preflight_chaining() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        fake_harness = tmp / "harness"
        shutil.copytree(
            HARNESS_ROOT,
            fake_harness,
            ignore=shutil.ignore_patterns(".git", "__pycache__", "*.pyc"),
        )
        for sname, cmd in (("stack-a", "echo a"), ("stack-b", "echo b")):
            sdir = fake_harness / "stacks" / sname
            sdir.mkdir(parents=True, exist_ok=True)
            (sdir / "stack.json").write_text(
                json.dumps({"schemaVersion": 1, "name": sname, "reviewPreflight": cmd}) + "\n",
                encoding="utf-8",
            )
        proj = tmp / "proj"
        proj.mkdir()
        (proj / "harness.json").write_text(
            json.dumps({"schemaVersion": 1, "projectName": "Multi", "stacks": ["stack-a", "stack-b"]}) + "\n",
            encoding="utf-8",
        )
        env = dict(os.environ, HARNESS_PROJECT_ROOT=str(proj))
        out = run(["python3", str(fake_harness / "bin" / "harness-config.py"), "shell-env"], cwd=proj, env=env).stdout
        assert "(echo a) && (echo b)" in out, out

    print("PASS: test_multi_stack_preflight_chaining")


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
        (proj / "planning" / "PLAN.md").write_text("# Plan\n\n- 001\n- 002\n- 003\n", encoding="utf-8")
        (proj / "planning" / "tasks" / "pending" / "001-scoped-ui.md").write_text(
            "# 001 — Scoped UI test\nRole: Tester\nVerification: ui-test (TimerFlowUITests)\n\n## Goal\nTest timer flow.\n",
            encoding="utf-8",
        )
        (proj / "planning" / "tasks" / "pending" / "002-multi-suite-ui.md").write_text(
            "# 002 — Multi-suite UI test\nRole: Tester\nVerification: ui-test ( `TimerFlowUITests` ,  SettingsFlowUITests )\n\n## Goal\nTest balanced suites.\n",
            encoding="utf-8",
        )
        (proj / "planning" / "tasks" / "pending" / "003-bare-ui.md").write_text(
            "# 003 — Bare UI test\nRole: Tester\nVerification: ui-test\n\n## Goal\nTest all flows.\n",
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
            "--only TimerFlowUITests",                      # Task 001: single suite
            "--only TimerFlowUITests,SettingsFlowUITests",  # Task 002: comma-separated multi-suite (trimmed)
            "",                                             # Task 003: bare Verification: ui-test
            "",                                             # Review gate: full when ui-test.sh lacks --changed
        ], invocations

    print("PASS: test_ui_test_suite_scoping")


def test_review_scoped_ui_tests() -> None:
    """Verifies review() runs --changed <review_base> on normal/fix rounds when supported,
    reports skipped UI tests accurately to the Reviewer, and runs full ui-test.sh on --full."""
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
        run(["sh", str(proj / ".harness" / "bin" / "init.sh"), "--stack", "none", "--name", "ScopedUiApp"], cwd=proj)

        (proj / "scripts" / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        ui_log = tmp / "ui-invocations.log"
        # Advertises --changed: runs UI suite when ui/ changed since <base>, skips with exit 0 for core-only changes.
        (proj / "scripts" / "ui-test.sh").write_text(
            f"#!/bin/sh\n"
            f"# Usage: scripts/ui-test.sh [--only <Suite[,SuiteB]> | --changed <base>]\n"
            f"set -eu\n"
            f'printf "%s\\n" "$*" >> "{ui_log}"\n'
            f'if [ "${{1:-}}" = "--changed" ]; then\n'
            f'    base="${{2:?missing base}}"\n'
            f'    if git diff --name-only "$base"..HEAD | grep -q "^src/ui/"; then\n'
            f'        echo "Running scoped UI tests (--changed $base): MainUITests"\n'
            f"        echo \"Test Case '-[MainUITests testOptional]' skipped (0.005 seconds)\"\n"
            f'        echo "Executed 4 tests, with 1 test skipped and 0 failures"\n'
            f"        exit 0\n"
            f"    else\n"
            f'        echo "Skipping UI tests: no UI suites affected since $base"\n'
            f"        exit 0\n"
            f"    fi\n"
            f"fi\n"
            f'echo "Running full UI test suite"\n'
            f"exit 0\n",
            encoding="utf-8",
        )
        for s in ("build.sh", "test.sh", "ui-test.sh"):
            (proj / "scripts" / s).chmod(0o755)
        (proj / "src" / "ui").mkdir(parents=True)
        (proj / "src" / "core").mkdir(parents=True)
        (proj / "src" / "ui" / "view.txt").write_text("v0\n", encoding="utf-8")
        (proj / "src" / "core" / "engine.txt").write_text("v0\n", encoding="utf-8")
        run(["git", "add", "-A"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Initial project"], cwd=proj)

        run(["git", "checkout", "-q", "-b", "auto/scoped-review"], cwd=proj)
        (proj / "planning" / "run").mkdir(parents=True, exist_ok=True)
        branch_base = run(["git", "rev-parse", "HEAD"], cwd=proj).stdout.strip()
        (proj / "planning" / "run" / "base-auto-scoped-review").write_text(branch_base + "\n", encoding="utf-8")
        (proj / "planning" / "PLAN.md").write_text("# Plan\n\n- 001\n", encoding="utf-8")
        (proj / "planning" / "tasks" / "pending" / "001-ui-feature.md").write_text(
            "# 001 — UI feature\nVerification: build-only\n\n## Goal\nUpdate UI.\n",
            encoding="utf-8",
        )
        run(["git", "add", "-A"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Add plan"], cwd=proj)

        mock_oc = fake_bin / "opencode"
        mock_oc.write_text(
            "#!/usr/bin/env python3\n"
            "import re, sys\n"
            "from pathlib import Path\n"
            "prompt = sys.argv[-1]\n"
            "tf = Path(re.search(r'Run task (\\S+)', prompt).group(1))\n"
            "if '001-ui-feature.md' in str(tf):\n"
            "    Path('src/ui/view.txt').write_text('v1\\n')\n"
            "elif '002-fix-core.md' in str(tf):\n"
            "    Path('src/core/engine.txt').write_text('v1\\n')\n"
            "tf.write_text(tf.read_text() + '\\n## Handover\\n- **Build**: ok\\n')\n",
            encoding="utf-8",
        )
        mock_oc.chmod(0o755)

        prompts_log = tmp / "reviewer-prompts.jsonl"
        mock_claude = fake_bin / "claude"
        mock_claude.write_text(
            f"#!/usr/bin/env python3\n"
            f"import json, re, sys\n"
            f"from pathlib import Path\n"
            f"prompt = sys.argv[2] if len(sys.argv) > 2 and sys.argv[1] == '-p' else ' '.join(sys.argv[1:])\n"
            f"with open({str(prompts_log)!r}, 'a', encoding='utf-8') as fh:\n"
            f"    fh.write(json.dumps(prompt) + '\\n')\n"
            f"out = Path(re.search(r'Write the review to ([^.]+\\.md)', prompt).group(1))\n"
            f"if 'Review tag: 1.' in prompt:\n"
            f"    Path('planning/tasks/pending/002-fix-core.md').write_text('# 002 — Fix core\\nVerification: build-only\\n\\n## Goal\\nFix core.\\n')\n"
            f"    out.write_text('VERDICT: fix\\n\\n## Findings\\n- Core tweak.\\n\\n## Checked\\nScoped UI passed.\\n')\n"
            f"else:\n"
            f"    out.write_text('VERDICT: pass\\n\\n## Findings\\nNone.\\n\\n## Checked\\nAll ok.\\n')\n"
            f"print(json.dumps({{'type': 'result', 'result': 'reviewed'}}))\n",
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

        # Commit hash of review 1 (used as prev_base for fix round 2)
        rev1_sha = run(["git", "log", "--grep=Add automated review 1", "--format=%H", "-n", "1"], cwd=proj).stdout.strip()
        assert rev1_sha and rev1_sha != branch_base

        # Now run review --full explicitly
        res_full = subprocess.run(
            ["scripts/run-plan.sh", "review", "--full"],
            cwd=proj,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            start_new_session=True,
        )
        assert res_full.returncode == 0, f"review --full failed:\n{res_full.stdout}\n{res_full.stderr}"

        invocations = ui_log.read_text(encoding="utf-8").splitlines()
        assert invocations == [
            f"--changed {branch_base}",  # Round 1: scoped from branch base (UI changed -> ran)
            f"--changed {rev1_sha}",     # Round 2 (fix round): scoped from prev_base (core-only -> skipped)
            "",                          # review --full: full UI test suite
        ], invocations

        prompts = [json.loads(line) for line in prompts_log.read_text(encoding="utf-8").splitlines()]
        assert len(prompts) == 3, prompts
        assert f"(passed, scoped --changed {branch_base})" in prompts[0], prompts[0]
        assert f"(skipped — scoped --changed {rev1_sha} found no affected UI suites" in prompts[1], prompts[1]
        assert "(passed, full suite)" in prompts[2], prompts[2]

        run_log = (proj / "planning" / "run" / "run.log").read_text(encoding="utf-8")
        assert f"running scoped UI tests (scripts/ui-test.sh --changed {branch_base})" in run_log, run_log
        assert f"scoped UI tests skipped (no UI suites affected since {rev1_sha})" in run_log, run_log
        assert "running full UI tests (scripts/ui-test.sh)" in run_log, run_log

    print("PASS: test_review_scoped_ui_tests")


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

        # Pinned SIMULATOR_UDID selects exact simulator directly
        pinned_env = dict(env, SIMULATOR_UDID="UDID-27-3-BASE")
        pinned_out = run(["scripts/test.sh"], cwd=proj, env=pinned_env).stdout
        assert "iPhone 17" in pinned_out and "UDID-27-3-BASE" in pinned_out, pinned_out
        xb_calls = [json.loads(line) for line in xb_log.read_text(encoding="utf-8").splitlines()]
        dest_idx = xb_calls[2].index("-destination")
        assert xb_calls[2][dest_idx + 1] == "platform=iOS Simulator,id=UDID-27-3-BASE", xb_calls[2]

    print("PASS: test_ios_templates")


def test_ios_slot_env_and_review_context() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        fake_bin = tmp / "fakebin"
        fake_bin.mkdir()
        created_log = tmp / "sim-created.log"

        runtimes_payload = {
            "runtimes": [
                {
                    "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-27-3",
                    "isAvailable": True,
                }
            ]
        }
        devices_payload = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-27-3": [
                    {"udid": "UDID-EXISTING-SLOT-2", "name": "Timall-Slot-2", "isAvailable": True},
                ]
            }
        }
        devicetypes_payload = {
            "devicetypes": [
                {"identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro", "name": "iPhone 18 Pro"},
            ]
        }
        mock_xcrun = fake_bin / "xcrun"
        mock_xcrun.write_text(
            f"#!/usr/bin/env python3\n"
            f"import json, sys\n"
            f"args = sys.argv[1:]\n"
            f"if args == ['simctl', 'list', 'runtimes', 'available', '-j']:\n"
            f"    print({json.dumps(json.dumps(runtimes_payload))})\n"
            f"elif args == ['simctl', 'list', 'devices', 'available', '-j']:\n"
            f"    print({json.dumps(json.dumps(devices_payload))})\n"
            f"elif args == ['simctl', 'list', 'devicetypes', '-j']:\n"
            f"    print({json.dumps(json.dumps(devicetypes_payload))})\n"
            f"elif args[:2] == ['simctl', 'create']:\n"
            f"    with open({str(created_log)!r}, 'a') as f:\n"
            f"        f.write('|'.join(args[2:]) + '\\n')\n"
            f"    print('UDID-CREATED-SLOT-1')\n"
            f"else:\n"
            f"    sys.exit(2)\n",
            encoding="utf-8",
        )
        mock_xcrun.chmod(0o755)

        slot_script = HARNESS_ROOT / "stacks" / "ios-swift" / "scripts" / "slot-env.sh"
        base_env = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}", HARNESS_PROJECT_NAME="Timall", HARNESS_SLOTS="2")
        base_env.pop("SIMULATOR_UDID", None)
        base_env.pop("UI_TEST_WORKERS", None)

        # Slot 1 does not exist yet -> created via simctl create
        out1 = run(["sh", str(slot_script)], cwd=tmp, env=dict(base_env, HARNESS_SLOT="1")).stdout
        assert "export SIMULATOR=Timall-Slot-1" in out1 or "export SIMULATOR='Timall-Slot-1'" in out1, out1
        assert "UDID-CREATED-SLOT-1" in out1, out1
        assert "export UI_TEST_WORKERS=" in out1, out1
        assert "Timall-Slot-1|com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro|com.apple.CoreSimulator.SimRuntime.iOS-27-3" in created_log.read_text(encoding="utf-8")

        # Slot 2 already exists -> reused without calling simctl create again
        out2 = run(["sh", str(slot_script)], cwd=tmp, env=dict(base_env, HARNESS_SLOT="2")).stdout
        assert "UDID-EXISTING-SLOT-2" in out2, out2
        assert len(created_log.read_text(encoding="utf-8").splitlines()) == 1

        # Re-applying the hook follows the number of active runs, but keeps a developer's own worker count
        pinned = dict(base_env, HARNESS_SLOT="1", SIMULATOR_UDID="UDID-CREATED-SLOT-1")
        auto = dict(pinned, UI_TEST_WORKERS="1", HARNESS_AUTO_UI_WORKERS="1")
        assert "unset UI_TEST_WORKERS" in run(["sh", str(slot_script)], cwd=tmp, env=dict(auto, HARNESS_SLOTS="1")).stdout
        assert "export UI_TEST_WORKERS=" in run(["sh", str(slot_script)], cwd=tmp, env=dict(auto, HARNESS_SLOTS="3")).stdout
        assert run(["sh", str(slot_script)], cwd=tmp, env=dict(pinned, UI_TEST_WORKERS="4")).stdout.strip() == ""

        # review-context.sh discovers .xcodeproj inside the worktree
        wt = tmp / "sample-wt"
        (wt / "MyApp" / "MyApp.xcodeproj" / "project.xcworkspace").mkdir(parents=True)
        ctx_script = HARNESS_ROOT / "stacks" / "ios-swift" / "scripts" / "review-context.sh"
        ctx_out = run(["sh", str(ctx_script)], cwd=wt, env=dict(os.environ, HARNESS_PROJECT_ROOT=str(wt))).stdout
        assert str((wt / "MyApp" / "MyApp.xcodeproj").resolve()) in ctx_out, ctx_out
        assert "XcodeOpenWorkspace" in ctx_out, ctx_out

    print("PASS: test_ios_slot_env_and_review_context")


def test_parallel_runs_end_to_end() -> None:
    """Verifies multi-run worktree slot pool, conflict-free planning files, slotEnvScript,
    conditional preflight & serialized review lock, status, clean merge-back, and slot recycling."""
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        fake_bin = tmp / "fakebin"
        fake_bin.mkdir()
        proj = tmp / "proj"
        proj.mkdir()

        run(["git", "init", "-q", "-b", "main"], cwd=proj)
        run(["git", "config", "user.email", "test@example.com"], cwd=proj)
        run(["git", "config", "user.name", "Test"], cwd=proj)
        run(["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "none", "--name", "ParApp"], cwd=proj)

        # Configure stack-agnostic parallel hooks directly in harness.json
        manifest_path = proj / "harness.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["slotEnvScript"] = "scripts/slot-env.sh"
        manifest["reviewContextScript"] = "scripts/review-ctx.sh"
        manifest["reviewPreflight"] = f"echo preflight:$HARNESS_RUN_ID >> '{tmp / 'preflight.log'}'"
        manifest["reviewPreflightWhenVerification"] = ["preview"]
        manifest["reviewLockWhenVerification"] = ["preview"]
        manifest["parallel"] = {"maxSlots": 2, "worktreeDir": str(tmp / "wt-pool")}
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
        run(["python3", str(proj / ".harness" / "bin" / "sync.py")], cwd=proj)

        slot_log = tmp / "slot-env.log"
        (proj / "scripts" / "slot-env.sh").write_text(
            "#!/bin/sh\n"
            "echo \"export SLOT_RESOURCE=res-$HARNESS_SLOT\"\n",
            encoding="utf-8",
        )
        (proj / "scripts" / "review-ctx.sh").write_text(
            "#!/bin/sh\n"
            "echo \"WorkspaceRoot: $HARNESS_PROJECT_ROOT\"\n",
            encoding="utf-8",
        )
        (proj / "scripts" / "build.sh").write_text(
            f"#!/bin/sh\n"
            f"printf '%s|%s\\n' \"${{HARNESS_RUN_ID:-single}}\" \"${{SLOT_RESOURCE:-none}}\" >> '{slot_log}'\n"
            f"if [ -n \"${{META_PROBE:-}}\" ]; then\n"
            f"    [ -d \"$(git rev-parse --git-common-dir)/harness-locks/meta.lock\" ] && echo held > \"$META_PROBE\" || echo free > \"$META_PROBE\"\n"
            f"fi\n"
            f"exit 0\n",
            encoding="utf-8",
        )
        (proj / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        for s in ("slot-env.sh", "review-ctx.sh", "build.sh", "test.sh"):
            (proj / "scripts" / s).chmod(0o755)

        (proj / "src").mkdir(exist_ok=True)
        (proj / "src" / "main.txt").write_text("init\n", encoding="utf-8")
        (proj / "tests").mkdir(exist_ok=True)
        (proj / "tests" / ".gitkeep").write_text("", encoding="utf-8")
        # Put an unrelated pending task on main to verify parallel runs only pick their own scoped tasks.
        (proj / "planning" / "tasks" / "pending" / "999-unrelated.md").write_text(
            "# 999 — Unrelated\nVerification: build-only\n\n## Goal\nUntouched.\n",
            encoding="utf-8",
        )
        run(["git", "add", "-A"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Initial parallel project"], cwd=proj)

        review_events = tmp / "review-events.jsonl"
        mock_claude = fake_bin / "claude"
        mock_claude.write_text(
            f"#!/usr/bin/env python3\n"
            f"import json, os, re, sys, time\n"
            f"from pathlib import Path\n"
            f"prompt = sys.argv[2] if len(sys.argv) > 2 and sys.argv[1] == '-p' else ' '.join(sys.argv[1:])\n"
            f"if 'Act as the Planner' in prompt:\n"
            f"    slug = re.search(r'Parallel run scope: (\\S+)\\.', prompt).group(1)\n"
            f"    plan_file = re.search(r'Write the plan to (\\S+)', prompt).group(1)\n"
            f"    Path(plan_file).parent.mkdir(parents=True, exist_ok=True)\n"
            f"    Path(plan_file).write_text(f'# Plan: {{slug}}\\n\\n- {{slug}}-01\\n- {{slug}}-02\\n')\n"
            f"    verif = 'preview' if slug in ('editor', 'runner') else 'build-only'\n"
            f"    Path(f'planning/tasks/pending/{{slug}}-01-first.md').write_text(\n"
            f"        f'# {{slug}}-01 — First {{slug}}\\nVerification: {{verif}}\\n\\n## Goal\\nFirst.\\n'\n"
            f"    )\n"
            f"    Path(f'planning/tasks/pending/{{slug}}-02-second.md').write_text(\n"
            f"        f'# {{slug}}-02 — Second {{slug}}\\nDepends on: {{slug}}-01\\nVerification: build-only\\n\\n## Goal\\nSecond.\\n'\n"
            f"    )\n"
            f"    print(json.dumps({{'type': 'result', 'result': 'planned'}}))\n"
            f"elif 'Act as the Reviewer' in prompt:\n"
            f"    out = Path(re.search(r'Write the review to (\\S+\\.md)', prompt).group(1))\n"
            f"    slug = os.environ.get('HARNESS_RUN_ID', 'single')\n"
            f"    assert f'WorkspaceRoot: {{Path.cwd().resolve()}}' in prompt, prompt\n"
            f"    t0 = time.time()\n"
            f"    time.sleep(0.4)\n"
            f"    t1 = time.time()\n"
            f"    with open({str(review_events)!r}, 'a', encoding='utf-8') as fh:\n"
            f"        fh.write(json.dumps({{'run': slug, 'start': t0, 'end': t1}}) + '\\n')\n"
            f"    out.write_text('VERDICT: pass\\n\\n## Findings\\nNone.\\n\\n## Checked\\nOk.\\n\\n## Sign-off Brief\\n- Done.\\n')\n"
            f"    print(json.dumps({{'type': 'result', 'result': 'reviewed'}}))\n",
            encoding="utf-8",
        )
        mock_claude.chmod(0o755)

        mock_oc = fake_bin / "opencode"
        mock_oc.write_text(
            "#!/usr/bin/env python3\n"
            "import os, re, sys\n"
            "from pathlib import Path\n"
            "prompt = sys.argv[-1]\n"
            "tf = Path(re.search(r'Run task (\\S+)', prompt).group(1))\n"
            "slug = os.environ.get('HARNESS_RUN_ID', 'single')\n"
            "Path(f'src/{slug}-{tf.stem}.txt').write_text('ok\\n')\n"
            "tf.write_text(tf.read_text() + '\\n## Handover\\n- **Build**: ok\\n')\n",
            encoding="utf-8",
        )
        mock_oc.chmod(0o755)

        env = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}")

        # 1. Plan two runs in parallel slots (slot-1 and slot-2)
        run(["scripts/run-plan.sh", "--run", "editor", "plan", "Editor phase"], cwd=proj, env=env)
        run(["scripts/run-plan.sh", "--run", "runner", "plan", "Runner phase"], cwd=proj, env=env)

        wt1 = tmp / "wt-pool" / "slot-1"
        wt2 = tmp / "wt-pool" / "slot-2"
        assert (wt1 / "planning" / "plans" / "editor.md").is_file()
        assert (wt2 / "planning" / "plans" / "runner.md").is_file()
        assert (wt1 / "planning" / "questions" / "editor.md").is_file()
        assert (wt2 / "planning" / "questions" / "runner.md").is_file()

        # Third run should fail cleanly because maxSlots == 2
        overflow = run(["scripts/run-plan.sh", "--run", "extra", "plan", "Overflow"], cwd=proj, env=env, check=False)
        assert overflow.returncode == 1 and "all 2 worktree slot(s) are in use" in overflow.stderr, overflow.stderr

        # 2. Execute both runs CONCURRENTLY with --non-interactive
        p1 = subprocess.Popen(
            ["scripts/run-plan.sh", "--run", "editor", "--non-interactive", "execute"],
            cwd=proj,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        p2 = subprocess.Popen(
            ["scripts/run-plan.sh", "--run", "runner", "--non-interactive", "execute"],
            cwd=proj,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )
        o1, e1 = p1.communicate(timeout=60)
        o2, e2 = p2.communicate(timeout=60)
        assert p1.returncode == 0, f"editor failed:\n{o1}\n{e1}"
        assert p2.returncode == 0, f"runner failed:\n{o2}\n{e2}"
        assert (wt1 / "planning" / "tasks" / "done" / "editor-01-first.md").is_file(), f"editor-01 not done:\n{o1}\n{e1}"
        assert (wt1 / "planning" / "tasks" / "done" / "editor-02-second.md").is_file(), f"editor-02 not done:\n{o1}\n{e1}"
        assert (wt2 / "planning" / "tasks" / "done" / "runner-01-first.md").is_file(), f"runner-01 not done:\n{o2}\n{e2}"
        assert (wt2 / "planning" / "tasks" / "done" / "runner-02-second.md").is_file(), f"runner-02 not done:\n{o2}\n{e2}"

        # Unrelated task 999 on main was NOT touched by either parallel run
        assert (wt1 / "planning" / "tasks" / "pending" / "999-unrelated.md").is_file()
        assert (wt2 / "planning" / "tasks" / "pending" / "999-unrelated.md").is_file()

        # Slot resources were isolated per run
        slot_entries = set(slot_log.read_text(encoding="utf-8").splitlines())
        assert "editor|res-1" in slot_entries and "runner|res-2" in slot_entries, slot_entries

        # Preview reviews were strictly serialized (intervals must not overlap)
        evts = [json.loads(line) for line in review_events.read_text(encoding="utf-8").splitlines()]
        assert len(evts) == 2, evts
        evts.sort(key=lambda x: x["start"])
        assert evts[0]["end"] <= evts[1]["start"] + 0.02, f"Reviews overlapped despite lock: {evts}"

        # Status lists both runs cleanly
        st = run(["scripts/run-plan.sh", "status"], cwd=proj, env=env).stdout
        assert "editor" in st and "runner" in st and "ready-for-signoff" in st, st

        # 3. Clean merge-back of both runs into main with zero conflicts. The slot metadata lock is free
        #    while the post-merge checks run, so other runs can start meanwhile.
        meta_seen = tmp / "meta-lock-during-checks"
        hook_env = dict(env, META_PROBE=str(meta_seen))
        run(["scripts/run-plan.sh", "merge", "editor"], cwd=proj, env=hook_env)
        assert meta_seen.read_text(encoding="utf-8").strip() == "free", meta_seen.read_text(encoding="utf-8")
        run(["scripts/run-plan.sh", "merge", "runner"], cwd=proj, env=env)
        assert (proj / "planning" / "plans" / "editor.md").is_file()
        assert (proj / "planning" / "plans" / "runner.md").is_file()
        assert (proj / "planning" / "tasks" / "done" / "editor-01-first.md").is_file()
        assert (proj / "planning" / "tasks" / "done" / "runner-01-first.md").is_file()
        assert len(list((proj / "planning" / "reviews").glob("*-editor-review-1.md"))) == 1
        assert len(list((proj / "planning" / "reviews").glob("*-runner-review-1.md"))) == 1

        # 4. Slot-1 is recycled for a new non-preview run (`core`), and review preflight is SKIPPED!
        (tmp / "preflight.log").unlink(missing_ok=True)
        run(["scripts/run-plan.sh", "--run", "core", "plan", "Core logic"], cwd=proj, env=env)
        assert (wt1 / "planning" / "plans" / "core.md").is_file(), "Expected slot-1 to be recycled!"
        res3 = subprocess.run(
            ["scripts/run-plan.sh", "--run", "core", "--non-interactive", "execute"],
            cwd=proj,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            start_new_session=True,
        )
        assert res3.returncode == 0, res3.stdout + res3.stderr
        assert not (tmp / "preflight.log").exists(), "Preflight should be skipped when no preview tasks exist!"

        # A signal stops the run instead of resuming it after the cleanup handler
        run(["scripts/run-plan.sh", "--run", "signal", "plan", "Signal phase"], cwd=proj, env=env)
        mock_oc.write_text("#!/bin/sh\ntouch \"$SIGNAL_STARTED\"\nsleep 2\n", encoding="utf-8")
        started = tmp / "signal-started"
        p_sig = subprocess.Popen(
            ["scripts/run-plan.sh", "--run", "signal", "--non-interactive", "execute"],
            cwd=proj,
            env=dict(env, SIGNAL_STARTED=str(started)),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        for _ in range(100):
            if started.exists():
                break
            time.sleep(0.1)
        assert started.exists(), "mock agent never started"
        p_sig.terminate()
        out_sig, _ = p_sig.communicate(timeout=30)
        assert p_sig.returncode == 143, f"expected 143, got {p_sig.returncode}:\n{out_sig}"
        assert "attempt 1:" not in out_sig, f"run resumed after the signal:\n{out_sig}"
        run(["scripts/run-plan.sh", "clean", "signal", "--force"], cwd=proj, env=env)

        # 5. Clean releases the slot cleanly
        run(["scripts/run-plan.sh", "clean", "core", "--force"], cwd=proj, env=env)
        st_after = run(["scripts/run-plan.sh", "status"], cwd=proj, env=env).stdout
        assert "No active parallel runs." in st_after and "Warm free slot(s):" in st_after, st_after

    print("PASS: test_parallel_runs_end_to_end")


def test_pluggable_runners_and_signoff() -> None:
    """Verifies pluggable runners (agy, gemini, codex, custom), plain-text arbiter extraction,
    mandatory plan approval (no AUTO_APPROVE_PLAN), and interactive signoff ([f] feedback + [a] approve)."""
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
        run(["sh", str(proj / ".harness" / "bin" / "init.sh"), "--stack", "none", "--name", "AgnosticApp"], cwd=proj)

        (proj / "scripts" / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj / "scripts" / "build.sh").chmod(0o755)
        (proj / "scripts" / "test.sh").chmod(0o755)
        (proj / "src").mkdir(exist_ok=True)
        (proj / "src" / "main.txt").write_text("init\n", encoding="utf-8")
        (proj / "tests").mkdir(exist_ok=True)
        (proj / "tests" / ".gitkeep").write_text("", encoding="utf-8")
        (proj / "docs" / "spec" / "core.md").write_text("# Core\n\nR1. Greet cleanly.\n", encoding="utf-8")

        runner_calls = tmp / "runner-calls.jsonl"
        # Configure agy for Planner/Reviewer, codex for Arbiter (plain-text output),
        # gemini for Executor, and custom for Tester. Also set AUTO_APPROVE_PLAN=1
        # to prove it is ignored and plan always stops for human approval.
        (proj / "scripts" / "automation.env").write_text(
            f'PLANNER_RUNNER="agy"\n'
            f'PLANNER_MODEL="Gemini 4 Neon (High)"\n'
            f'REVIEWER_RUNNER="agy"\n'
            f'REVIEWER_MODEL="Gemini 4 Neon (High)"\n'
            f'ARBITER_RUNNER="codex"\n'
            f'ARBITER_MODEL="o3"\n'
            f'EXECUTOR_RUNNER="gemini"\n'
            f'EXECUTOR_MODEL="gemini-2.5-pro"\n'
            f'TESTER_RUNNER="custom"\n'
            f'TESTER_MODEL="local-model"\n'
            f'TESTER_CMD=\'python3 "{fake_bin}/custom-agent.py"\'\n'
            f'ESCALATION_RUNNER="agy"\n'
            f'ESCALATION_MODEL="Gemini 4 Carbon (High)"\n'
            f'MAX_ATTEMPTS=1\n'
            f'MAX_REVIEW_ROUNDS=1\n'
            f'AUTO_APPROVE_PLAN=1\n',
            encoding="utf-8",
        )

        run(["git", "add", "-A"], cwd=proj)
        run(["git", "commit", "-q", "-m", "Initial project"], cwd=proj)

        # Mock agy (handles Planner, Sign-off feedback Planner, and Reviewer)
        mock_agy = fake_bin / "agy"
        mock_agy.write_text(
            f"#!/usr/bin/env python3\n"
            f"import json, re, sys\n"
            f"from pathlib import Path\n"
            f"argv = sys.argv[1:]\n"
            f"with open({str(runner_calls)!r}, 'a', encoding='utf-8') as fh:\n"
            f"    fh.write(json.dumps({{'bin': 'agy', 'argv': argv}}) + '\\n')\n"
            f"prompt = argv[argv.index('-p') + 1]\n"
            f"if 'Sign-off feedback' in prompt:\n"
            f"    Path('planning/tasks/pending/003-fix-spacing.md').write_text('# 003 — Fix spacing\\nVerification: build-only\\n\\n## Goal\\nFix spacing.\\n')\n"
            f"    Path('planning/tasks/pending/004-test-spacing.md').write_text('# 004 — Regression test spacing\\nRole: Tester\\nDepends on: 003\\nVerification: unit\\n\\n## Goal\\nRegression test.\\n')\n"
            f"    Path('planning/PLAN.md').write_text(Path('planning/PLAN.md').read_text() + '\\n### Fix tasks after sign-off round 1\\n- 003, 004\\n')\n"
            f"    print(json.dumps({{'type': 'result', 'result': 'feedback planned'}}))\n"
            f"elif 'Act as the Planner' in prompt:\n"
            f"    Path('planning/PLAN.md').write_text('# Plan\\n\\n- 001\\n- 002\\n')\n"
            f"    Path('planning/tasks/pending/001-impl.md').write_text('# 001 — Impl\\nVerification: unit\\n\\n## Goal\\nImpl.\\n')\n"
            f"    Path('planning/tasks/pending/002-tests.md').write_text('# 002 — Tests\\nRole: Tester\\nDepends on: 001\\nVerification: unit\\n\\n## Goal\\nTests.\\n')\n"
            f"    print(json.dumps({{'type': 'result', 'result': 'planned'}}))\n"
            f"elif 'Act as the Reviewer' in prompt:\n"
            f"    out = Path(re.search(r'Write the review to (\\S+\\.md)', prompt).group(1))\n"
            f"    out.write_text('VERDICT: pass\\n\\n## Findings\\nNone.\\n\\n## Checked\\nAll green.\\n\\n## Sign-off Brief\\n- **What was built:** Greeting module.\\n- **Automated checks passed:** unit tests passed.\\n- **Spot-check manually:** None — fully covered by automated checks.\\n')\n"
            f"    print(json.dumps({{'type': 'result', 'result': 'reviewed'}}))\n",
            encoding="utf-8",
        )
        mock_agy.chmod(0o755)

        # Mock gemini (Executor)
        mock_gemini = fake_bin / "gemini"
        mock_gemini.write_text(
            f"#!/usr/bin/env python3\n"
            f"import json, re, sys\n"
            f"from pathlib import Path\n"
            f"argv = sys.argv[1:]\n"
            f"with open({str(runner_calls)!r}, 'a', encoding='utf-8') as fh:\n"
            f"    fh.write(json.dumps({{'bin': 'gemini', 'argv': argv}}) + '\\n')\n"
            f"prompt = argv[argv.index('-p') + 1]\n"
            f"tf = Path(re.search(r'Run task (\\S+)', prompt).group(1))\n"
            f"Path('src/greet.txt').write_text('hello\\n')\n"
            f"tf.write_text(tf.read_text() + '\\n## Handover\\n- **Build**: ok\\n')\n"
            f"print(json.dumps({{'type': 'result', 'response': 'done'}}))\n",
            encoding="utf-8",
        )
        mock_gemini.chmod(0o755)

        # Mock custom runner (Tester)
        mock_custom = fake_bin / "custom-agent.py"
        mock_custom.write_text(
            f"#!/usr/bin/env python3\n"
            f"import json, os, re\n"
            f"from pathlib import Path\n"
            f"with open({str(runner_calls)!r}, 'a', encoding='utf-8') as fh:\n"
            f"    fh.write(json.dumps({{'bin': 'custom', 'role': os.environ['HARNESS_AGENT_ROLE'], 'model': os.environ['HARNESS_AGENT_MODEL']}}) + '\\n')\n"
            f"prompt = os.environ['HARNESS_AGENT_PROMPT']\n"
            f"tf = Path(re.search(r'Run task (\\S+)', prompt).group(1))\n"
            f"Path('tests/test_greet.txt').write_text('ok\\n')\n"
            f"tf.write_text(tf.read_text() + '\\n## Handover\\n- **Build**: ok\\n')\n",
            encoding="utf-8",
        )
        mock_custom.chmod(0o755)

        # Mock codex (plain-text Arbiter check via extract-result unit test)
        mock_codex = fake_bin / "codex"
        mock_codex.write_text("#!/bin/sh\necho 'VERDICT: resolved'\n", encoding="utf-8")
        mock_codex.chmod(0o755)

        env = dict(os.environ, PATH=f"{fake_bin}:{os.environ['PATH']}")

        # 0. doctor.py reports the configured runners (agy, gemini, codex, custom)
        doc_out = run(["python3", str(proj / ".harness" / "bin" / "doctor.py")], cwd=proj, env=env).stdout
        assert "ok: agy" in doc_out and "ok: gemini" in doc_out and "ok: codex" in doc_out and "custom runner" in doc_out, doc_out

        # 1. arbiter.py extract-result supports plain-text runner logs + extract-section works
        plain_log = tmp / "plain-arbiter.log"
        plain_log.write_text("Thinking...\nVERDICT: resolved\n\n## Citation\nR1.\n\n## Answer\nUse R1.\n", encoding="utf-8")
        extracted = tmp / "plain-arbiter.md"
        run(["python3", str(ARBITER_PY), "extract-result", str(plain_log), str(extracted)], cwd=proj)
        assert run(["python3", str(ARBITER_PY), "verdict", str(extracted)], cwd=proj).stdout.strip() == "resolved"
        sec_out = run(["python3", str(ARBITER_PY), "extract-section", str(extracted), "Answer"], cwd=proj).stdout.strip()
        assert sec_out == "Use R1.", sec_out

        # 2. Plan runs via agy (--mode=accept-edits) and ALWAYS stops for human approval even though AUTO_APPROVE_PLAN=1
        run(["scripts/run-plan.sh", "plan", "Core greeting"], cwd=proj, env=env)
        assert (proj / "planning" / "tasks" / "pending" / "001-impl.md").is_file()
        assert not (proj / "planning" / "tasks" / "done" / "001-impl.md").exists(), "Plan must not auto-execute!"

        # 3. Execute runs Executor via gemini, Tester via custom, and Review via agy (--mode=auto --sandbox)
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
        assert (proj / "planning" / "tasks" / "done" / "001-impl.md").is_file()
        assert (proj / "planning" / "tasks" / "done" / "002-tests.md").is_file()
        calls = [json.loads(line) for line in runner_calls.read_text(encoding="utf-8").splitlines()]
        assert calls[0]["bin"] == "agy" and "--mode=accept-edits" in calls[0]["argv"], calls[0]
        assert calls[1]["bin"] == "gemini" and "--approval-mode" in calls[1]["argv"], calls[1]
        assert calls[2] == {"bin": "custom", "role": "tester", "model": "local-model"}, calls[2]
        assert calls[3]["bin"] == "agy" and "--mode=auto" in calls[3]["argv"] and "--sandbox" in calls[3]["argv"], calls[3]

        # 4. Interactive signoff [f] captures feedback, creates fix + regression test tasks, and stops for approval
        def run_pty(cmd: list[str], script_steps: list[tuple[str, bytes]]) -> str:
            mfd, sfd = pty.openpty()

            def _ctty() -> None:
                os.setsid()
                fcntl.ioctl(sfd, termios.TIOCSCTTY, 0)

            p = subprocess.Popen(cmd, cwd=proj, env=env, stdin=sfd, stdout=sfd, stderr=sfd, preexec_fn=_ctty)
            os.close(sfd)
            buf = ""
            idx = 0
            deadline = time.time() + 15
            while time.time() < deadline:
                rlist, _, _ = select.select([mfd], [], [], 0.2)
                if rlist:
                    try:
                        chunk = os.read(mfd, 4096).decode("utf-8", errors="replace")
                    except OSError:
                        break
                    if not chunk:
                        break
                    buf += chunk
                    while idx < len(script_steps) and script_steps[idx][0] in buf:
                        os.write(mfd, script_steps[idx][1])
                        idx += 1
                if p.poll() is not None:
                    break
            os.close(mfd)
            assert p.wait(timeout=5) == 0, buf
            assert idx == len(script_steps), f"Only matched {idx}/{len(script_steps)} prompts:\n{buf}"
            return buf

        fb_buf = run_pty(
            ["scripts/run-plan.sh", "signoff"],
            [
                ("Greeting module.", b"f\n"),
                ("Enter feedback items", b"Fix button spacing\n\n"),
            ],
        )
        assert "Fix tasks ready" in fb_buf, fb_buf
        assert (proj / "planning" / "FEEDBACK.md").is_file()
        assert "Fix button spacing" in (proj / "planning" / "FEEDBACK.md").read_text(encoding="utf-8")
        assert (proj / "planning" / "tasks" / "pending" / "003-fix-spacing.md").is_file()
        assert (proj / "planning" / "tasks" / "pending" / "004-test-spacing.md").is_file()

        # 5. Interactive approve alias ([a]) approves and prints Ready to merge
        ap_buf = run_pty(
            ["scripts/run-plan.sh", "approve"],
            [("[a] approve & finish", b"a\n")],
        )
        assert "Ready to merge" in ap_buf, ap_buf

    print("PASS: test_pluggable_runners_and_signoff")


def test_non_destructive_adoption() -> None:
    """Verifies non-destructive adoption of an already-running project:
    1. Pre-existing custom AGENTS.md & non-trivial CLAUDE.md migrated to docs/project-rules.md
       (or backed up to *.pre-harness.bak when docs/project-rules.md already exists).
    2. .claude/skills/ with symlinks to .agents/skills/ + real unmigrated skills is migrated
       safely into .agents/skills/ and replaced with symlink -> ../.agents/skills; skills are
       auto-registered in harness.json and recognized by doctor.py.
    3. .claude/skills/ with real skills when .agents/skills/ does not exist yet is moved intact.
    4. Conflict case: differing real .claude/skills/skill-a vs .agents/skills/skill-a fails
       safely without deleting either copy.
    5. Pre-existing .mcp.json, .claude/settings.json, and opencode.json are backed up to
       *.pre-harness.bak on first-time adoption.
    6. Re-running init.sh and scripts/check.sh is idempotent with zero drift and no spurious backups.
    """
    core_agents = (HARNESS_ROOT / "core" / "AGENTS.md").read_text(encoding="utf-8")
    core_claude = (HARNESS_ROOT / "core" / "CLAUDE.md").read_text(encoding="utf-8")

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)

        # --- Case 1, 2, 4, 5: Full adoption of an existing project ---
        proj = tmp / "existing-app"
        proj.mkdir()
        run(["git", "init", "-q", "-b", "main"], cwd=proj)
        run(["git", "config", "user.email", "test@example.com"], cwd=proj)
        run(["git", "config", "user.name", "Test"], cwd=proj)

        custom_agents = "# Existing App Instructions\n\nAlways use strict mode and check API schemas.\n"
        custom_claude = "# Claude Notes\n\nPrefer concise diffs in this repo.\n"
        (proj / "AGENTS.md").write_text(custom_agents, encoding="utf-8")
        (proj / "CLAUDE.md").write_text(custom_claude, encoding="utf-8")

        # Existing skills: skill-a in .agents/skills + symlink in .claude/skills; real skill-b only in .claude/skills
        (proj / ".agents" / "skills" / "skill-a").mkdir(parents=True)
        (proj / ".agents" / "skills" / "skill-a" / "SKILL.md").write_text("# Skill A\nBody A\n", encoding="utf-8")
        (proj / ".claude" / "skills" / "skill-b").mkdir(parents=True)
        (proj / ".claude" / "skills" / "skill-b" / "SKILL.md").write_text("# Skill B\nBody B\n", encoding="utf-8")
        (proj / ".claude" / "skills" / "skill-b" / "extra.txt").write_text("extra asset\n", encoding="utf-8")
        (proj / ".claude" / "skills" / "skill-a").symlink_to("../../.agents/skills/skill-a")

        # Pre-existing agent configs
        orig_claude_settings = json.dumps({"permissions": {"allow": ["Read(*)"]}}, indent=2) + "\n"
        orig_mcp_json = json.dumps({"mcpServers": {"custom-db": {"command": "db-mcp"}}}, indent=2) + "\n"
        orig_opencode_json = json.dumps({"customFlag": True}, indent=2) + "\n"
        (proj / ".claude" / "settings.json").write_text(orig_claude_settings, encoding="utf-8")
        (proj / ".mcp.json").write_text(orig_mcp_json, encoding="utf-8")
        (proj / "opencode.json").write_text(orig_opencode_json, encoding="utf-8")

        init_out = run(
            ["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "none", "--name", "ExistingApp"],
            cwd=proj,
        ).stdout

        # 1. Custom AGENTS.md & CLAUDE.md preserved in docs/project-rules.md; root files synced to core
        rules_file = proj / "docs" / "project-rules.md"
        assert rules_file.is_file()
        rules_txt = rules_file.read_text(encoding="utf-8")
        assert "Always use strict mode and check API schemas." in rules_txt, rules_txt
        assert "Prefer concise diffs in this repo." in rules_txt, rules_txt
        assert "Read alongside `AGENTS.md`" in rules_txt, rules_txt
        assert (proj / "AGENTS.md").read_text(encoding="utf-8") == core_agents
        assert (proj / "CLAUDE.md").read_text(encoding="utf-8") == core_claude
        assert "migrate: AGENTS.md -> docs/project-rules.md" in init_out, init_out
        assert "migrate: CLAUDE.md -> docs/project-rules.md" in init_out, init_out

        # 2. Skills migrated non-destructively and registered in harness.json
        claude_skills = proj / ".claude" / "skills"
        assert claude_skills.is_symlink() and os.readlink(claude_skills) == "../.agents/skills"
        assert (proj / ".agents" / "skills" / "skill-a" / "SKILL.md").read_text(encoding="utf-8") == "# Skill A\nBody A\n"
        assert (proj / ".agents" / "skills" / "skill-b" / "SKILL.md").read_text(encoding="utf-8") == "# Skill B\nBody B\n"
        assert (proj / ".agents" / "skills" / "skill-b" / "extra.txt").read_text(encoding="utf-8") == "extra asset\n"
        assert "migrate: .claude/skills/skill-b -> .agents/skills/skill-b" in init_out, init_out

        manifest = json.loads((proj / "harness.json").read_text(encoding="utf-8"))
        assert "docs/project-rules.md" in manifest["projectRules"], manifest
        assert manifest["skills"] == ["skill-a", "skill-b"], manifest

        doc_out = run(["python3", str(proj / ".harness" / "bin" / "doctor.py")], cwd=proj, check=False).stdout
        assert "ok: skill-a" in doc_out and "ok: skill-b" in doc_out, doc_out

        # 4. Pre-existing agent configs backed up to .pre-harness.bak before sync
        assert (proj / ".claude" / "settings.json.pre-harness.bak").read_text(encoding="utf-8") == orig_claude_settings
        assert (proj / ".mcp.json.pre-harness.bak").read_text(encoding="utf-8") == orig_mcp_json
        assert (proj / "opencode.json.pre-harness.bak").read_text(encoding="utf-8") == orig_opencode_json
        assert "backup: .claude/settings.json -> .claude/settings.json.pre-harness.bak" in init_out, init_out
        assert "backup: .mcp.json -> .mcp.json.pre-harness.bak" in init_out, init_out
        assert "backup: opencode.json -> opencode.json.pre-harness.bak" in init_out, init_out
        assert ".pre-harness.bak" in init_out, init_out

        # 5. Idempotency: remove backups after "merging", re-run init.sh + scripts/check.sh -> zero drift, no new backups
        for bak in (
            proj / ".claude" / "settings.json.pre-harness.bak",
            proj / ".mcp.json.pre-harness.bak",
            proj / "opencode.json.pre-harness.bak",
        ):
            bak.unlink()

        rerun_out = run(
            ["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "none", "--name", "ExistingApp"],
            cwd=proj,
        ).stdout
        assert "backup:" not in rerun_out, rerun_out
        assert "migrate:" not in rerun_out, rerun_out
        assert not list(proj.rglob("*.pre-harness.bak")), list(proj.rglob("*.pre-harness.bak"))

        (proj / "scripts" / "build.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj / "scripts" / "test.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        (proj / "scripts" / "build.sh").chmod(0o755)
        (proj / "scripts" / "test.sh").chmod(0o755)
        chk_out = run(["scripts/check.sh"], cwd=proj).stdout
        assert "ok: harness-managed files are in sync" in chk_out, chk_out

        # --- Case 1b: Pre-existing docs/project-rules.md + custom AGENTS.md -> backup instead of discarding ---
        proj_existing_rules = tmp / "existing-rules-app"
        proj_existing_rules.mkdir()
        run(["git", "init", "-q", "-b", "main"], cwd=proj_existing_rules)
        (proj_existing_rules / "docs").mkdir(parents=True)
        orig_rules = "# Handcrafted Rules\n\nKeep these intact.\n"
        (proj_existing_rules / "docs" / "project-rules.md").write_text(orig_rules, encoding="utf-8")
        (proj_existing_rules / "AGENTS.md").write_text("# Legacy Agents\nLegacy rule.\n", encoding="utf-8")
        (proj_existing_rules / "CLAUDE.md").write_text("@AGENTS.md\n", encoding="utf-8")

        out_existing = run(
            ["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "none", "--name", "ExistingRules"],
            cwd=proj_existing_rules,
        ).stdout
        assert (proj_existing_rules / "docs" / "project-rules.md").read_text(encoding="utf-8") == orig_rules
        assert (proj_existing_rules / "AGENTS.md.pre-harness.bak").read_text(encoding="utf-8") == "# Legacy Agents\nLegacy rule.\n"
        assert not (proj_existing_rules / "CLAUDE.md.pre-harness.bak").exists()
        assert "backup: AGENTS.md -> AGENTS.md.pre-harness.bak" in out_existing, out_existing
        assert (proj_existing_rules / "AGENTS.md").read_text(encoding="utf-8") == core_agents

        # --- Case 2b: .claude/skills exists with real skills while .agents/skills does not exist yet ---
        proj_claude_only = tmp / "claude-skills-only"
        proj_claude_only.mkdir()
        run(["git", "init", "-q", "-b", "main"], cwd=proj_claude_only)
        (proj_claude_only / ".claude" / "skills" / "solo-skill").mkdir(parents=True)
        (proj_claude_only / ".claude" / "skills" / "solo-skill" / "SKILL.md").write_text("# Solo\n", encoding="utf-8")

        out_solo = run(
            ["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "none", "--name", "SoloSkills"],
            cwd=proj_claude_only,
        ).stdout
        assert (proj_claude_only / ".claude" / "skills").is_symlink()
        assert os.readlink(proj_claude_only / ".claude" / "skills") == "../.agents/skills"
        assert (proj_claude_only / ".agents" / "skills" / "solo-skill" / "SKILL.md").read_text(encoding="utf-8") == "# Solo\n"
        solo_manifest = json.loads((proj_claude_only / "harness.json").read_text(encoding="utf-8"))
        assert solo_manifest["skills"] == ["solo-skill"], solo_manifest
        assert "migrate: .claude/skills -> .agents/skills" in out_solo, out_solo

        # --- Case 3: Conflict between differing real .claude/skills/skill-a and .agents/skills/skill-a ---
        proj_conflict = tmp / "conflict-app"
        proj_conflict.mkdir()
        run(["git", "init", "-q", "-b", "main"], cwd=proj_conflict)
        (proj_conflict / ".agents" / "skills" / "skill-a").mkdir(parents=True)
        (proj_conflict / ".agents" / "skills" / "skill-a" / "SKILL.md").write_text("# Skill A (agents version)\n", encoding="utf-8")
        (proj_conflict / ".claude" / "skills" / "skill-a").mkdir(parents=True)
        (proj_conflict / ".claude" / "skills" / "skill-a" / "SKILL.md").write_text("# Skill A (claude version)\n", encoding="utf-8")
        (proj_conflict / ".claude" / "skills" / "skill-c").mkdir(parents=True)
        (proj_conflict / ".claude" / "skills" / "skill-c" / "SKILL.md").write_text("# Skill C\n", encoding="utf-8")

        conflict_res = run(
            ["sh", str(HARNESS_ROOT / "bin" / "init.sh"), "--stack", "none", "--name", "ConflictApp"],
            cwd=proj_conflict,
            check=False,
        )
        assert conflict_res.returncode != 0, "Expected conflict to fail safely"
        assert "skill-a" in conflict_res.stderr and "differs from" in conflict_res.stderr, conflict_res.stderr
        # Neither copy was deleted or overwritten, and .claude/skills remains an untouched real directory
        assert not (proj_conflict / ".claude" / "skills").is_symlink()
        assert (proj_conflict / ".agents" / "skills" / "skill-a" / "SKILL.md").read_text(encoding="utf-8") == "# Skill A (agents version)\n"
        assert (proj_conflict / ".claude" / "skills" / "skill-a" / "SKILL.md").read_text(encoding="utf-8") == "# Skill A (claude version)\n"
        assert (proj_conflict / ".claude" / "skills" / "skill-c" / "SKILL.md").read_text(encoding="utf-8") == "# Skill C\n"

    print("PASS: test_non_destructive_adoption")


def test_ios_check_nested_qualification() -> None:
    checker = HARNESS_ROOT / "stacks" / "ios-swift" / "scripts" / "check-nested-qualification.py"
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)

        # Clean multi-file fixture covering every allowed case (should pass with 0 findings).
        clean = tmp / "clean"
        clean.mkdir()
        (clean / "Card.swift").write_text(
            """import SwiftUI

struct Card: View {
    private static let wideWidth: CGFloat = 560

    private struct Content: View {
        var body: some View { EmptyView() }
    }

    private struct Sizing: ViewModifier {
        // ViewModifier.Content is shadowed by Card.Content; Self.Content is required.
        func body(content: Self.Content) -> some View { content }
    }

    private struct Layout {
        let isWide: Bool
        init(width: CGFloat) {
            // Static member of enclosing type called from nested type requires Card.
            isWide = width >= Card.wideWidth
        }
    }

    var body: some View {
        let _ = "Card.BarData in string is ignored"
        // Card.BarData in comment is ignored
        BarArea(data: BarData(value: Self.wideWidth))
    }

    static func helper() -> Int { 1 }
}

#Preview {
    Card.BarArea(data: Card.BarData(value: 0))
}
""",
            encoding="utf-8",
        )
        (clean / "Card+BarArea.swift").write_text(
            """import SwiftUI

extension Card {
    struct BarData: Equatable {
        let value: CGFloat
        var count: Int { Card.helper() }
    }

    struct BarArea: View {
        let data: BarData
        var body: some View { EmptyView() }
    }

    struct Item {}

    struct Shadowed {
        struct Item {}
        // Card.Item is shadowed by Shadowed.Item, so Card.Item is required.
        let outer: Card.Item
    }
}

extension Card.BarArea {
    // Top-level `extension Outer.Inner` does not put `Outer` siblings in unqualified scope.
    func makeData() -> Card.BarData {
        Card.BarData(value: 1)
    }
}

extension Card.Shadowed: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { true }
}
""",
            encoding="utf-8",
        )
        res_clean = run(["python3", "-I", str(checker), str(clean)], cwd=HARNESS_ROOT, check=False)
        assert res_clean.returncode == 0, f"Unexpected findings on clean fixture:\n{res_clean.stdout}\n{res_clean.stderr}"

        # Violating fixture covering redundant `Owner.`, `Self.`, and nested-of-nested prefixes.
        bad = tmp / "bad"
        bad.mkdir()
        (bad / "Card.swift").write_text(
            """struct Card {
    struct BarData {}
    struct Outer {
        struct Sub {}
        let a: Outer.Sub
        let b: Card.Outer.Sub
        let c: Self.Sub
    }
    func make() -> Self.BarData {
        Card.BarData()
    }
}
""",
            encoding="utf-8",
        )
        (bad / "Card+Area.swift").write_text(
            """extension Card {
    struct BarArea {
        let data: Card.BarData
    }
}
""",
            encoding="utf-8",
        )
        res_bad = run(["python3", "-I", str(checker), str(bad)], cwd=HARNESS_ROOT, check=False)
        assert res_bad.returncode == 1, f"Expected findings on bad fixture:\n{res_bad.stdout}"
        lines = res_bad.stdout.strip().splitlines()
        assert len(lines) == 6, f"Expected 6 findings, got {len(lines)}:\n{res_bad.stdout}"
        assert any("Card.swift:5:" in line and "'Outer.'" in line for line in lines), res_bad.stdout
        assert any("Card.swift:6:" in line and "'Card.Outer.'" in line for line in lines), res_bad.stdout
        assert any("Card.swift:7:" in line and "'Self.'" in line for line in lines), res_bad.stdout
        assert any("Card.swift:9:" in line and "'Self.'" in line for line in lines), res_bad.stdout
        assert any("Card.swift:10:" in line and "'Card.'" in line for line in lines), res_bad.stdout
        assert any("Card+Area.swift:3:" in line and "'Card.'" in line for line in lines), res_bad.stdout

    print("PASS: test_ios_check_nested_qualification")


def test_ios_check_view_type_order() -> None:
    checker = HARNESS_ROOT / "stacks" / "ios-swift" / "scripts" / "check-view-type-order.py"
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)

        # Clean multi-file fixture covering every allowed case (should pass with 0 findings).
        clean = tmp / "clean"
        clean.mkdir()
        (clean / "Card.swift").write_text(
            """import SwiftUI

struct Card<Primary: View>: View {
    let body: String
    let primary: Primary

    var body: some View {
        let _ = "struct Ignored: View {}"
        Row(title: body)
    }

    func helper() {
        struct LocalModel {}
        struct LocalView: View {
            var body: some View { EmptyView() }
        }
        _ = (LocalModel(), LocalView())
    }

    private struct Row: View {
        let title: String
        var body: some View { Text(verbatim: title) }
    }

    private struct Wrapper<Content: View>: Equatable {
        let count: Int
    }

    private struct Sizing: ViewModifier {
        func body(content: Content) -> some View { content }
    }

    private enum Mode {
        case compact, wide
    }
}

private enum PreviewData {
    static let title = "Sample"
}

private struct CardPreview: View {
    var body: some View {
        Card(body: PreviewData.title, primary: EmptyView())
    }
}

#Preview {
    CardPreview()
}
""",
            encoding="utf-8",
        )
        (clean / "Card+BarArea.swift").write_text(
            """import SwiftUI

extension Card {
    struct BarArea: View {
        var body: some View { EmptyView() }
    }

    struct BarContent: Equatable, SwiftUI.View {
        var body: some View { EmptyView() }
    }

    struct Bridge: UIViewRepresentable {
        func makeUIView(context: Context) -> UIView { UIView() }
        func updateUIView(_ uiView: UIView, context: Context) {}
    }

    struct BarData: Equatable {
        let value: Int
    }

    enum MotionState {
        case idle
    }
}
""",
            encoding="utf-8",
        )
        res_clean = run(["python3", "-I", str(checker), str(clean)], cwd=HARNESS_ROOT, check=False)
        assert res_clean.returncode == 0, f"Unexpected findings on clean fixture:\n{res_clean.stdout}\n{res_clean.stderr}"

        # Violating fixture covering interleaved extension types, data-before-View,
        # generic non-View `<Content: View>` before View, and nested types above `var body`.
        bad = tmp / "bad"
        bad.mkdir()
        (bad / "Card.swift").write_text(
            """import SwiftUI

struct Card: View {
    private enum Route {
        case detail
    }

    private struct Header: View {
        var body: some View { EmptyView() }
    }

    var body: some View {
        Header()
    }

    private struct Metrics {
        let width: CGFloat
    }

    private struct Footer: View {
        var body: some View { EmptyView() }
    }
}
""",
            encoding="utf-8",
        )
        (bad / "Card+BarArea.swift").write_text(
            """import SwiftUI

extension Card {
    struct BarArea: View {
        var body: some View { EmptyView() }
    }

    struct BarData: Equatable {}

    struct BarContent: View {
        var body: some View { EmptyView() }
    }

    struct GenericHolder<Content: View> {}

    struct BarRow: View {
        var body: some View { EmptyView() }
    }
}
""",
            encoding="utf-8",
        )
        res_bad = run(["python3", "-I", str(checker), str(bad)], cwd=HARNESS_ROOT, check=False)
        assert res_bad.returncode == 1, f"Expected findings on bad fixture:\n{res_bad.stdout}"
        lines = res_bad.stdout.strip().splitlines()
        assert len(lines) == 6, f"Expected 6 findings, got {len(lines)}:\n{res_bad.stdout}"
        assert any("Card.swift:4:" in line and "'Route'" in line and "below 'var body'" in line for line in lines), res_bad.stdout
        assert any("Card.swift:8:" in line and "'Header'" in line and "below 'var body'" in line for line in lines), res_bad.stdout
        assert any("Card.swift:8:" in line and "'Header'" in line and "'Route'" in line for line in lines), res_bad.stdout
        assert any("Card.swift:20:" in line and "'Footer'" in line and "'Route'" in line for line in lines), res_bad.stdout
        assert any("Card+BarArea.swift:10:" in line and "'BarContent'" in line and "'BarData'" in line for line in lines), res_bad.stdout
        assert any("Card+BarArea.swift:16:" in line and "'BarRow'" in line and "'BarData'" in line for line in lines), res_bad.stdout

        # Generic data struct `<Content: View>` before a View must still be treated as non-View.
        generic_bad = tmp / "generic_bad"
        generic_bad.mkdir()
        (generic_bad / "Box+Nested.swift").write_text(
            """import SwiftUI

extension Box {
    struct Holder<Content: View> {}
    struct Row: View {
        var body: some View { EmptyView() }
    }
}
""",
            encoding="utf-8",
        )
        res_generic = run(["python3", "-I", str(checker), str(generic_bad)], cwd=HARNESS_ROOT, check=False)
        assert res_generic.returncode == 1, f"Expected finding on generic_bad:\n{res_generic.stdout}"
        assert "Box+Nested.swift:5:" in res_generic.stdout and "'Holder'" in res_generic.stdout, res_generic.stdout

    print("PASS: test_ios_check_view_type_order")


def main() -> int:
    test_core_is_stack_agnostic()
    test_syntax()
    test_stack_none_isolation()
    test_ios_stack_pack()
    test_ios_check_nested_qualification()
    test_ios_check_view_type_order()
    test_android_stack_pack()
    test_android_templates_and_guards()
    test_web_ts_stack_pack()
    test_web_ts_templates_and_guards()
    test_multi_stack_preflight_chaining()
    test_arbiter_py_unit()
    test_vendored_update_lifecycle()
    test_non_destructive_adoption()
    test_run_plan_end_to_end()
    test_ui_test_suite_scoping()
    test_review_scoped_ui_tests()
    test_ios_templates()
    test_ios_slot_env_and_review_context()
    test_pluggable_runners_and_signoff()
    test_parallel_runs_end_to_end()
    print("\nALL HARNESS CHECKS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
