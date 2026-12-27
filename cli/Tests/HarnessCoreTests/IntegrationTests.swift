import Foundation
import Testing
@testable import HarnessCore

@Suite("HarnessCore Comprehensive Integration", .serialized)
struct IntegrationTests {
    private static var harnessRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HarnessCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // cli
            .deletingLastPathComponent() // agent-harness
    }

    private func initGitRepo(at dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = try ProcessRunner.git(["init", "-q", "-b", "main"], cwd: dir)
        _ = try ProcessRunner.git(["config", "user.email", "test@example.com"], cwd: dir)
        _ = try ProcessRunner.git(["config", "user.name", "Test"], cwd: dir)
    }

    @Test func coreDocsAndCodeAreStackAgnostic() throws {
        let forbidden = ["SwiftUI", "xcodebuild", "xcrun simctl", "gradlew", "Next.js"]
        let coreDir = Self.harnessRoot.appendingPathComponent("core")
        for file in FileUtilities.walkFiles(roots: [coreDir], skipDirNames: [".git"]) {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in forbidden {
                #expect(!text.contains(word), "Found stack-specific '\(word)' in \(file.path)")
            }
        }
    }

    @Test func automationEnvLoaderHandlesQuotesAndDefaults() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("auto-env-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try """
        # Comment line
        PLANNER_RUNNER="claude"
        REVIEWER_RUNNER=opencode # inline comment
        ARBITER_RUNNER="${ARBITER_RUNNER:-$REVIEWER_RUNNER}"
        CUSTOM_AGENT_CMD='echo "$HARNESS_AGENT_PROMPT"'
        MAX_ATTEMPTS=4
        """.write(to: tmp, atomically: true, encoding: .utf8)

        let loaded = AutomationEnvLoader.load(fileURL: tmp, baseEnv: [:])
        #expect(loaded["PLANNER_RUNNER"] == "claude")
        #expect(loaded["REVIEWER_RUNNER"] == "opencode")
        #expect(loaded["ARBITER_RUNNER"] == "opencode")
        #expect(loaded["CUSTOM_AGENT_CMD"] == #"echo "$HARNESS_AGENT_PROMPT""#)
        #expect(loaded["MAX_ATTEMPTS"] == "4")

        let overridden = AutomationEnvLoader.load(fileURL: tmp, baseEnv: ["ARBITER_RUNNER": "agy"])
        #expect(overridden["ARBITER_RUNNER"] == "agy")
    }

    @Test func stackNoneAndRolePathGuards() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("stack-none-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try initGitRepo(at: tmp)

        let rc = try InitManager.run(options: .init(
            stack: "none",
            projectName: "PlainApp",
            harnessDir: Self.harnessRoot,
            projectRoot: tmp
        ))
        #expect(rc == 0)

        let cfg = try HarnessConfig.loadMerged(projectRoot: tmp, harnessDir: tmp.appendingPathComponent(".harness"))
        #expect(cfg.stacks.isEmpty)
        #expect(cfg.stackCLIs.isEmpty)

        // Executor cannot edit docs/spec or .harness, can edit src/
        #expect(try cfg.verifyPaths(role: "executor", taskFile: "", paths: ["src/main.swift"]).isEmpty)
        #expect(try cfg.verifyPaths(role: "executor", taskFile: "", paths: ["docs/spec/app.md"]) == ["docs/spec/app.md"])
        #expect(try cfg.verifyPaths(role: "executor", taskFile: "", paths: [".harness/bin/harness"]) == [".harness/bin/harness"])

        // Tester can only edit testPaths, taskFile, QUESTIONS.md
        #expect(try cfg.verifyPaths(role: "tester", taskFile: "planning/tasks/pending/001-t.md", paths: ["tests/a.swift", "planning/tasks/pending/001-t.md", "planning/QUESTIONS.md"]).isEmpty)
        #expect(try cfg.verifyPaths(role: "tester", taskFile: "planning/tasks/pending/001-t.md", paths: ["src/app.swift"]) == ["src/app.swift"])

        // Planner/reviewer only planning/**
        #expect(try cfg.verifyPaths(role: "planner_reviewer", taskFile: "", paths: ["planning/PLAN.md"]).isEmpty)
        #expect(try cfg.verifyPaths(role: "planner_reviewer", taskFile: "", paths: ["src/app.swift"]) == ["src/app.swift"])

        // Spec editor only docs/spec/** and QUESTIONS
        #expect(try cfg.verifyPaths(role: "spec_editor", taskFile: "", paths: ["docs/spec/x.md", "planning/QUESTIONS.md"]).isEmpty)
        #expect(try cfg.verifyPaths(role: "spec_editor", taskFile: "", paths: ["src/app.swift"]) == ["src/app.swift"])
    }

    @Test func nonDestructiveAdoptionMigratesInstructionsAndSkills() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("adopt-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try initGitRepo(at: tmp)

        try "# Legacy Agent Rules\nKeep modules small.\n".write(to: tmp.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: tmp.appendingPathComponent(".claude/skills/custom-skill"), withIntermediateDirectories: true)
        try "# Custom Skill\n".write(to: tmp.appendingPathComponent(".claude/skills/custom-skill/SKILL.md"), atomically: true, encoding: .utf8)
        try "{\"existing\": true}\n".write(to: tmp.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)

        let rc = try InitManager.run(options: .init(
            stack: "web-ts",
            projectName: "ExistingWeb",
            harnessDir: Self.harnessRoot,
            projectRoot: tmp
        ))
        #expect(rc == 0)

        let webRules = try String(contentsOf: tmp.appendingPathComponent("docs/web-rules.md"), encoding: .utf8)
        #expect(webRules.contains("Keep modules small."))
        #expect(fm.fileExists(atPath: tmp.appendingPathComponent(".claude/settings.json.pre-harness.bak").path))
        #expect(fm.fileExists(atPath: tmp.appendingPathComponent(".agents/skills/custom-skill/SKILL.md").path))
        #expect(PlatformUtils.isSymlink(tmp.appendingPathComponent(".claude/skills")))
        #expect(PlatformUtils.readSymlink(tmp.appendingPathComponent(".claude/skills")) == "../.agents/skills")
    }

    @Test func vendoredUpdateCheckAndExportLifecycle() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("vendor-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }

        let proj = tmp.appendingPathComponent("proj")
        let fakeHarness = tmp.appendingPathComponent("harness-copy")
        try initGitRepo(at: proj)
        try initGitRepo(at: fakeHarness)

        // Copy bin/, core/, LICENSE, README.md, stacks/web-ts into fakeHarness
        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("bin"), to: fakeHarness.appendingPathComponent("bin"))
        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("core"), to: fakeHarness.appendingPathComponent("core"))
        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("LICENSE"), to: fakeHarness.appendingPathComponent("LICENSE"))
        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("README.md"), to: fakeHarness.appendingPathComponent("README.md"))
        try fm.createDirectory(at: fakeHarness.appendingPathComponent("stacks"), withIntermediateDirectories: true)
        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("stacks/web-ts"), to: fakeHarness.appendingPathComponent("stacks/web-ts"))
        _ = try ProcessRunner.git(["add", "-A"], cwd: fakeHarness)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "initial"], cwd: fakeHarness)

        let initRC = try InitManager.run(options: .init(
            stack: "web-ts",
            projectName: "VendorTest",
            harnessDir: fakeHarness,
            projectRoot: proj
        ))
        #expect(initRC == 0)

        // Mutate a vendored file and verify update refuses without --force, then exports cleanly.
        let edited = proj.appendingPathComponent(".harness/core/AGENTS.md")
        let orig = try String(contentsOf: edited, encoding: .utf8)
        try (orig + "\n<!-- local edit -->\n").write(to: edited, atomically: true, encoding: .utf8)

        #expect(UpdateManager.check(projectRoot: proj) == 1)
        #expect(try UpdateManager.update(options: .init(fromDir: fakeHarness.path, noDoctor: true), projectRoot: proj) == 1)
        #expect(try UpdateManager.exportEdits(projectRoot: proj, destArg: fakeHarness.path) == 0)

        let exportedText = try String(contentsOf: fakeHarness.appendingPathComponent("core/AGENTS.md"), encoding: .utf8)
        #expect(exportedText.contains("<!-- local edit -->"))

        // --force overwrites local edits cleanly.
        #expect(try UpdateManager.update(options: .init(fromDir: fakeHarness.path, force: true, noDoctor: true), projectRoot: proj) == 0)
    }

    @Test func parallelRunsSlotsLocksMergeAndClean() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("parallel-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let repo = tmp.appendingPathComponent("repo")
        let wtDir = tmp.appendingPathComponent("wts")
        try initGitRepo(at: repo)

        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = try ProcessRunner.git(["add", "-A"], cwd: repo)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "init"], cwd: repo)

        let prevCwd = fm.currentDirectoryPath
        _ = fm.changeCurrentDirectoryPath(repo.path)
        defer { _ = fm.changeCurrentDirectoryPath(prevCwd) }

        // Allocate 2 slots with maxSlots = 2.
        #expect(try RunsManager.ensureRun(slug: "editor", maxSlots: 2, worktreeDir: wtDir.path) == 0)
        #expect(try RunsManager.ensureRun(slug: "runner", maxSlots: 2, worktreeDir: wtDir.path) == 0)
        // 3rd run exceeds maxSlots = 2.
        #expect(try RunsManager.ensureRun(slug: "third", maxSlots: 2, worktreeDir: wtDir.path) == 1)

        // Commit a change + passing review on `editor` worktree, then merge it.
        let slot1 = wtDir.appendingPathComponent("slot-1")
        try "feature\n".write(to: slot1.appendingPathComponent("feature.txt"), atomically: true, encoding: .utf8)
        try fm.createDirectory(at: slot1.appendingPathComponent("planning/reviews"), withIntermediateDirectories: true)
        let revRel = "planning/reviews/2026-12-27-editor-review-1.md"
        try "VERDICT: pass\n\n## Sign-off Brief\nLooks great.\n".write(to: slot1.appendingPathComponent(revRel), atomically: true, encoding: .utf8)
        try (revRel + "\n").write(to: slot1.appendingPathComponent("planning/run/base-auto-editor.review-file"), atomically: true, encoding: .utf8)
        _ = try ProcessRunner.git(["add", "-A"], cwd: slot1)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "editor work"], cwd: slot1)

        #expect(try RunsManager.merge(slug: "editor", noChecks: true, allowUnreviewed: false, deleteWorktree: false) == 0)
        #expect(fm.fileExists(atPath: repo.appendingPathComponent("feature.txt").path))

        // Now slot 1 is free and recycled for `third`!
        #expect(try RunsManager.ensureRun(slug: "third", maxSlots: 2, worktreeDir: wtDir.path) == 0)

        // Force-clean both remaining runs.
        #expect(try RunsManager.clean(slug: "runner", deleteWorktree: true, force: true) == 0)
        #expect(try RunsManager.clean(slug: "third", deleteWorktree: true, force: true) == 0)
    }

    @Test func runPlanEndToEndWithMockAgent() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("runplan-e2e-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let proj = tmp.appendingPathComponent("proj")
        try initGitRepo(at: proj)

        let initRC = try InitManager.run(options: .init(
            stack: "none",
            projectName: "MockApp",
            harnessDir: Self.harnessRoot,
            projectRoot: proj
        ))
        #expect(initRC == 0)

        // Make build.sh and test.sh succeed cleanly.
        try "#!/bin/sh\nexit 0\n".write(to: proj.appendingPathComponent("scripts/build.sh"), atomically: true, encoding: .utf8)
        try PlatformUtils.setExecutable(proj.appendingPathComponent("scripts/build.sh"))
        try "#!/bin/sh\nexit 0\n".write(to: proj.appendingPathComponent("scripts/test.sh"), atomically: true, encoding: .utf8)
        try PlatformUtils.setExecutable(proj.appendingPathComponent("scripts/test.sh"))

        // Point scripts/check.sh directly to our compiled debug `harness` binary via HARNESS_BIN_DIR.
        let candidateBinDirs = [
            Self.harnessRoot.appendingPathComponent("cli/.build/out/Products/Debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/arm64-apple-macosx/debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/x86_64-unknown-linux-gnu/debug"),
        ]
        let binDir = candidateBinDirs.first {
            fm.isExecutableFile(atPath: $0.appendingPathComponent("harness").path)
        }?.path ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path

        // Write a mock custom agent script that handles planner, executor, and reviewer roles.
        let mockAgent = tmp.appendingPathComponent("mock-agent.sh")
        try """
        #!/bin/sh
        set -eu
        case "$HARNESS_AGENT_ROLE" in
          planner)
            mkdir -p planning/tasks/pending
            printf '# Plan\\n' > planning/PLAN.md
            cat > planning/tasks/pending/001-hello.md <<'EOF'
        # 001 — Add hello
        Role: Executor
        Verification: unit
        Files: src/hello.txt
        EOF
            ;;
          executor)
            mkdir -p src
            printf 'hello world\\n' > src/hello.txt
            printf '\\n## Handover\\nDone.\\n' >> planning/tasks/pending/001-hello.md
            ;;
          reviewer)
            out=$(printf '%s' "$HARNESS_AGENT_PROMPT" | sed -n 's/.*Write the review to \\([^ ]*\\).*/\\1/p' | sed 's/\\.$//')
            mkdir -p "$(dirname "$out")"
            printf 'VERDICT: pass\\n\\n## Sign-off Brief\\nAll good.\\n' > "$out"
            ;;
        esac
        """.write(to: mockAgent, atomically: true, encoding: .utf8)
        try PlatformUtils.setExecutable(mockAgent)

        try """
        PLANNER_RUNNER="custom"
        PLANNER_MODEL="mock"
        EXECUTOR_RUNNER="custom"
        EXECUTOR_MODEL="mock"
        TESTER_RUNNER="custom"
        TESTER_MODEL="mock"
        REVIEWER_RUNNER="custom"
        REVIEWER_MODEL="mock"
        ESCALATION_RUNNER="custom"
        ESCALATION_MODEL="mock"
        CUSTOM_AGENT_CMD="\(mockAgent.path)"
        MAX_ATTEMPTS=2
        MAX_REVIEW_ROUNDS=1
        """.write(to: proj.appendingPathComponent("scripts/automation.env"), atomically: true, encoding: .utf8)

        _ = try ProcessRunner.git(["add", "-A"], cwd: proj)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "initial commit"], cwd: proj)

        var runEnv = ProcessInfo.processInfo.environment
        runEnv["HARNESS_PROJECT_ROOT"] = proj.path
        runEnv["HARNESS_NON_INTERACTIVE"] = "1"
        runEnv["HARNESS_BIN_DIR"] = binDir

        let prevCwd = fm.currentDirectoryPath
        _ = fm.changeCurrentDirectoryPath(proj.path)
        defer { _ = fm.changeCurrentDirectoryPath(prevCwd) }

        #expect(try RunPlanOrchestrator.run(arguments: ["plan", "Add hello"], environment: runEnv) == 0)
        #expect(fm.fileExists(atPath: proj.appendingPathComponent("planning/tasks/pending/001-hello.md").path))

        #expect(try RunPlanOrchestrator.run(arguments: ["execute"], environment: runEnv) == 0)
        #expect(fm.fileExists(atPath: proj.appendingPathComponent("src/hello.txt").path))
        #expect(fm.fileExists(atPath: proj.appendingPathComponent("planning/tasks/done/001-hello.md").path))

        // Verify review artifact was created with VERDICT: pass
        let reviews = try fm.contentsOfDirectory(atPath: proj.appendingPathComponent("planning/reviews").path)
        #expect(reviews.count == 1)
    }
}
