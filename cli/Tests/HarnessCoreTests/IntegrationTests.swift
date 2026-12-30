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

    @Test func arbiterParallelChatBriefUsesScopedPathsAndMainSync() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("chat-brief-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try initGitRepo(at: tmp)

        let qURL = tmp.appendingPathComponent("planning/questions/billing.md")
        try fm.createDirectory(at: qURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        # Open questions

        ## Q1 — Retry backoff window
        - Severity: blocking
        How long should invoice retries wait?
        """.write(to: qURL, atomically: true, encoding: .utf8)

        let brief = Arbiter.buildChatBrief(
            qPath: qURL,
            arbiterPath: nil,
            baseCommit: "",
            includeWording: false,
            cwd: tmp,
            questionsRel: "planning/questions/billing.md",
            runID: "billing",
            baseBranch: "main"
        )
        #expect(brief.contains("planning/questions/billing.md"))
        #expect(!brief.contains("planning/QUESTIONS.md"))
        #expect(brief.contains("planning/run/active/billing/"))
        #expect(brief.contains("harness_resolve_question"))
        #expect(brief.contains("on `main`"))
    }

    @Test func designerBridgeDirtyGuardBriefsMirrorAndSpecSync() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("designer-bridge-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let proj = tmp.appendingPathComponent("proj")
        let wtDir = tmp.appendingPathComponent("wts")
        try initGitRepo(at: proj)

        let initRC = try InitManager.run(options: .init(
            stack: "none",
            projectName: "BridgeApp",
            harnessDir: Self.harnessRoot,
            projectRoot: proj
        ))
        #expect(initRC == 0)

        // Create initial committed spec.
        let specFile = proj.appendingPathComponent("docs/spec/billing.md")
        try "# Billing\n\n- **R1. Currency.** Always USD.\n".write(to: specFile, atomically: true, encoding: .utf8)
        _ = try ProcessRunner.git(["add", "-A"], cwd: proj)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "initial"], cwd: proj)

        let prevCwd = fm.currentDirectoryPath
        _ = fm.changeCurrentDirectoryPath(proj.path)
        defer { _ = fm.changeCurrentDirectoryPath(prevCwd) }

        // 1. Write a per-run design brief on main.
        let (briefURL, syncedEarly, dirtyBefore) = try DesignerBridge.writeBrief(
            mainRoot: proj,
            slug: "billing",
            content: "Prioritize idempotent retries."
        )
        #expect(briefURL.path.hasSuffix("planning/run/briefs/billing.md"))
        #expect(!syncedEarly)
        #expect(dirtyBefore.isEmpty)

        // 2. Uncommitted spec edit on main must block `run-plan --run billing plan`.
        try "# Billing\n\n- **R1. Currency.** USD or EUR.\n".write(to: specFile, atomically: true, encoding: .utf8)
        #expect(DesignerBridge.dirtySpecPaths(in: proj) == ["docs/spec/billing.md"])

        var runEnv = ProcessInfo.processInfo.environment
        runEnv["HARNESS_PROJECT_ROOT"] = proj.path
        runEnv["HARNESS_NON_INTERACTIVE"] = "1"
        runEnv["HARNESS_WORKTREE_DIR"] = wtDir.path

        #expect(try RunPlanOrchestrator.run(arguments: ["--run", "billing", "plan", "Billing phase 1"], environment: runEnv) == 1)

        // 3. Commit spec on main, allocate slot, auto-copy brief, and verify mirror.
        _ = try ProcessRunner.git(["add", "docs/spec/billing.md"], cwd: proj)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "update billing spec"], cwd: proj)
        #expect(try RunsManager.ensureRun(slug: "billing", maxSlots: 2, worktreeDir: wtDir.path) == 0)

        let wt = try #require(try RunsManager.worktreeURL(forRun: "billing", startDir: proj))
        #expect(try DesignerBridge.copyBriefToWorktree(mainRoot: proj, worktree: wt, slug: "billing"))
        let copiedBrief = try String(contentsOf: wt.appendingPathComponent("planning/run/design-brief.md"), encoding: .utf8)
        #expect(copiedBrief.contains("Prioritize idempotent retries."))

        // Add plan, pending task, and blocking question in worktree, then refresh mirror.
        try fm.createDirectory(at: wt.appendingPathComponent("planning/plans"), withIntermediateDirectories: true)
        try fm.createDirectory(at: wt.appendingPathComponent("planning/questions"), withIntermediateDirectories: true)
        try fm.createDirectory(at: wt.appendingPathComponent("planning/tasks/pending"), withIntermediateDirectories: true)
        try "# Billing Plan\n".write(to: wt.appendingPathComponent("planning/plans/billing.md"), atomically: true, encoding: .utf8)
        try "# billing-01 — Add ledger\nRole: Executor\n".write(to: wt.appendingPathComponent("planning/tasks/pending/billing-01-ledger.md"), atomically: true, encoding: .utf8)
        try "# Open questions\n\n## Q1 — Rounding mode\n- Severity: blocking\nRound half-up?\n".write(to: wt.appendingPathComponent("planning/questions/billing.md"), atomically: true, encoding: .utf8)
        _ = try ProcessRunner.git(["add", "-A"], cwd: wt)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "add billing plan"], cwd: wt)

        let (_, commonDir) = try RunsManager.getRepoTopology(startDir: proj)
        DesignerBridge.refreshActiveMirror(mainRoot: proj, commonDir: commonDir, slug: "billing")

        let mirrorDir = DesignerBridge.activeMirrorDir(mainRoot: proj, slug: "billing")
        #expect(!PlatformUtils.isSymlink(mirrorDir.appendingPathComponent("plan.md")))
        #expect(fm.fileExists(atPath: mirrorDir.appendingPathComponent("plan.md").path))
        #expect(fm.fileExists(atPath: mirrorDir.appendingPathComponent("questions.md").path))
        #expect(fm.fileExists(atPath: mirrorDir.appendingPathComponent("tasks/billing-01-ledger.md").path))
        #expect(fm.fileExists(atPath: mirrorDir.appendingPathComponent("meta.json").path))

        // 4. Resolve question refuses if main has uncommitted spec edit (never auto-commits on main).
        try "# Billing\n\n- **R1. Currency.** USD or EUR.\n- **R2. Rounding.** Half-up.\n".write(to: specFile, atomically: true, encoding: .utf8)
        #expect(throws: DesignerBridgeError.self) {
            _ = try DesignerBridge.resolveQuestionFromMain(slug: "billing", questionTarget: "Q1", startDir: proj)
        }

        // 5. Commit spec on main -> specSyncStatus shows aheadOnMain -> resolveQuestionFromMain syncs & clears Q1.
        _ = try ProcessRunner.git(["add", "docs/spec/billing.md"], cwd: proj)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "add rounding rule R2"], cwd: proj)
        let stBefore = DesignerBridge.specSyncStatus(mainRoot: proj, worktree: wt, baseBranch: "main")
        #expect(stBefore.aheadOnMain == ["docs/spec/billing.md"])
        #expect(stBefore.aheadInWorktree.isEmpty)

        let resolved = try DesignerBridge.resolveQuestionFromMain(slug: "billing", questionTarget: "Q1", startDir: proj)
        #expect(resolved.removedTargets == ["Q1"])
        #expect(resolved.syncedFiles == ["docs/spec/billing.md"])
        #expect(resolved.remainingBlocking == 0)

        let wtSpec = try String(contentsOf: wt.appendingPathComponent("docs/spec/billing.md"), encoding: .utf8)
        #expect(wtSpec.contains("R2. Rounding."))

        // 6. Clean removes mirror and brief cleanly.
        #expect(try RunsManager.clean(slug: "billing", deleteWorktree: true, force: true) == 0)
        #expect(!fm.fileExists(atPath: mirrorDir.path))
        #expect(!fm.fileExists(atPath: briefURL.path))
    }

    @Test func mcpServerDesignerWorkflowSyncAndHeadlessGuard() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("mcp-e2e-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let proj = tmp.appendingPathComponent("proj")
        let wtDir = tmp.appendingPathComponent("wts")
        try initGitRepo(at: proj)

        let initRC = try InitManager.run(options: .init(
            stack: "none",
            projectName: "MCPApp",
            harnessDir: Self.harnessRoot,
            projectRoot: proj
        ))
        #expect(initRC == 0)

        // Verify SyncEngine installed harness-designer skill, registered harness MCP in .mcp.json + settings.json,
        // and excluded it from automation-settings.json + spec-editor-settings.json.
        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".agents/skills/harness-designer/SKILL.md").path))
        let mcpJSON = try HarnessConfig.loadJSONObject(at: proj.appendingPathComponent(".mcp.json"))
        let mcpServers = mcpJSON["mcpServers"] as? [String: Any]
        #expect(mcpServers?["harness"] != nil)

        let claudeSettings = try HarnessConfig.loadJSONObject(at: proj.appendingPathComponent(".claude/settings.json"))
        let enabledInteractive = (claudeSettings["enabledMcpjsonServers"] as? [String]) ?? []
        #expect(enabledInteractive.contains("harness"))

        let autoSettings = try HarnessConfig.loadJSONObject(at: proj.appendingPathComponent(".claude/automation-settings.json"))
        let enabledAuto = (autoSettings["enabledMcpjsonServers"] as? [String]) ?? []
        #expect(!enabledAuto.contains("harness"))

        let specSettings = try HarnessConfig.loadJSONObject(at: proj.appendingPathComponent(".claude/spec-editor-settings.json"))
        let enabledSpec = (specSettings["enabledMcpjsonServers"] as? [String]) ?? []
        #expect(!enabledSpec.contains("harness"))

        // Configure fast mock scripts & custom mock agent for end-to-end MCP plan + execute.
        try "#!/bin/sh\nexit 0\n".write(to: proj.appendingPathComponent("scripts/build.sh"), atomically: true, encoding: .utf8)
        try PlatformUtils.setExecutable(proj.appendingPathComponent("scripts/build.sh"))
        try "#!/bin/sh\nexit 0\n".write(to: proj.appendingPathComponent("scripts/test.sh"), atomically: true, encoding: .utf8)
        try PlatformUtils.setExecutable(proj.appendingPathComponent("scripts/test.sh"))

        let candidateBinDirs = [
            Self.harnessRoot.appendingPathComponent("cli/.build/out/Products/Debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/arm64-apple-macosx/debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/x86_64-unknown-linux-gnu/debug"),
        ]
        let binDir = candidateBinDirs.first {
            fm.isExecutableFile(atPath: $0.appendingPathComponent("harness").path)
        }?.path ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path

        let mockAgent = tmp.appendingPathComponent("mock-mcp-agent.sh")
        try """
        #!/bin/sh
        set -eu
        case "$HARNESS_AGENT_ROLE" in
          planner)
            mkdir -p planning/plans planning/tasks/pending
            printf '# Auth Plan\\n- auth-01: Add login\\n' > planning/plans/auth.md
            cat > planning/tasks/pending/auth-01-login.md <<'EOF'
        # auth-01 — Add login
        Role: Executor
        Verification: unit
        Files: src/auth.txt
        EOF
            ;;
          executor)
            mkdir -p src
            printf 'logged in\\n' > src/auth.txt
            printf '\\n## Handover\\nDone.\\n' >> planning/tasks/pending/auth-01-login.md
            ;;
          reviewer)
            out=$(printf '%s' "$HARNESS_AGENT_PROMPT" | sed -n 's/.*Write the review to \\([^ ]*\\).*/\\1/p' | sed 's/\\.$//')
            mkdir -p "$(dirname "$out")"
            printf 'VERDICT: pass\\n\\n## Sign-off Brief\\nAuth shipped.\\n' > "$out"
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

        try "# Auth Spec\n\n- **R1. Login.** Basic login.\n".write(
            to: proj.appendingPathComponent("docs/spec/auth.md"),
            atomically: true,
            encoding: .utf8
        )
        _ = try ProcessRunner.git(["add", "-A"], cwd: proj)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "initial"], cwd: proj)

        var env = ProcessInfo.processInfo.environment
        env["HARNESS_PROJECT_ROOT"] = proj.path
        env["HARNESS_WORKTREE_DIR"] = wtDir.path
        env["HARNESS_BIN_DIR"] = binDir
        env.removeValue(forKey: "HARNESS_HEADLESS")

        let prevCwd = fm.currentDirectoryPath
        _ = fm.changeCurrentDirectoryPath(proj.path)
        defer { _ = fm.changeCurrentDirectoryPath(prevCwd) }

        // 1. Headless guard: tools/list is empty and tools/call returns isError: true.
        var headlessEnv = env
        headlessEnv["HARNESS_HEADLESS"] = "1"
        let headlessList = try #require(MCPServer.handleRequest(["jsonrpc": "2.0", "id": 1, "method": "tools/list"], projectRoot: proj, environment: headlessEnv))
        let headlessTools = ((headlessList["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        #expect(headlessTools.isEmpty)

        let headlessCall = try #require(MCPServer.handleRequest([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "harness_status", "arguments": [:]],
        ], projectRoot: proj, environment: headlessEnv))
        #expect(((headlessCall["result"] as? [String: Any])?["isError"] as? Bool) == true)

        // 2. Interactive session sees all 7 tools.
        let listResp = try #require(MCPServer.handleRequest(["jsonrpc": "2.0", "id": 3, "method": "tools/list"], projectRoot: proj, environment: env))
        let tools = ((listResp["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        #expect(tools.count == 7)

        func callTool(_ name: String, _ args: [String: Any] = [:]) throws -> (text: String, isError: Bool) {
            let resp = try #require(MCPServer.handleRequest([
                "jsonrpc": "2.0", "id": 10, "method": "tools/call",
                "params": ["name": name, "arguments": args],
            ], projectRoot: proj, environment: env))
            let result = try #require(resp["result"] as? [String: Any])
            let content = try #require(result["content"] as? [[String: Any]])
            let text = (content.first?["text"] as? String) ?? ""
            let isErr = (result["isError"] as? Bool) ?? false
            return (text, isErr)
        }

        // 3. Verify harness_status includes explicit repo identity (projectName + repoRoot).
        let resolvedProj = proj.standardizedFileURL.resolvingSymlinksInPath()
        let statusRes = try callTool("harness_status")
        #expect(!statusRes.isError)
        let statusObj = try #require((try JSONSerialization.jsonObject(with: Data(statusRes.text.utf8))) as? [String: Any])
        #expect((statusObj["projectName"] as? String) == "MCPApp")
        #expect((statusObj["repoRoot"] as? String) == resolvedProj.path)

        // 4. Write brief -> plan (wait: true) -> read plan & task.
        let briefRes = try callTool("harness_write_brief", ["slug": "auth", "content": "Keep login minimal."])
        #expect(!briefRes.isError)

        let planRes = try callTool("harness_plan", ["slug": "auth", "topic": "Auth phase 1", "wait": true])
        #expect(!planRes.isError)
        #expect(planRes.text.contains("Auth Plan"))
        #expect(planRes.text.contains("MCPApp"))
        #expect(planRes.text.contains(resolvedProj.path))

        let readTask = try callTool("harness_read_run", ["slug": "auth", "task_id": "auth-01"])
        #expect(!readTask.isError)
        #expect(readTask.text.contains("Add login"))
        #expect(readTask.text.contains("MCPApp"))
        #expect(readTask.text.contains(resolvedProj.path))

        // 5. Execute requires confirmed_by_human: true.
        let deniedExec = try callTool("harness_execute", ["slug": "auth", "confirmed_by_human": false])
        #expect(deniedExec.isError)

        let execRes = try callTool("harness_execute", ["slug": "auth", "confirmed_by_human": true, "wait": true])
        #expect(!execRes.isError)

        let reviewRes = try callTool("harness_read_run", ["slug": "auth", "section": "review"])
        #expect(!reviewRes.isError)
        #expect(reviewRes.text.contains("VERDICT: pass"))
        #expect(reviewRes.text.contains("MCPApp"))
        #expect(reviewRes.text.contains(resolvedProj.path))

        // 5. Verify the compiled `harness mcp` binary speaks clean line-delimited JSON-RPC over STDIO (zero stray stdout).
        let harnessBin = URL(fileURLWithPath: binDir).appendingPathComponent("harness")
        if fm.isExecutableFile(atPath: harnessBin.path) {
            let stdioInput = [
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#,
                #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
                #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"harness_status","arguments":{}}}"#,
            ].joined(separator: "\n") + "\n"
            let res = try ProcessRunner.run(
                executable: harnessBin.path,
                arguments: ["mcp"],
                cwd: proj,
                environment: env,
                stdinData: Data(stdioInput.utf8)
            )
            #expect(res.succeeded)
            let outLines = res.stdout
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            // Exactly 3 responses (notifications/initialized produces none), every single line valid JSON-RPC.
            #expect(outLines.count == 3)
            for line in outLines {
                let data = try #require(line.data(using: .utf8))
                let obj = try #require((try JSONSerialization.jsonObject(with: data)) as? [String: Any])
                #expect((obj["jsonrpc"] as? String) == "2.0")
                #expect(obj["result"] != nil)
            }
        }

        // Cleanup slot.
        #expect(try RunsManager.clean(slug: "auth", deleteWorktree: true, force: true) == 0)
    }

    @Test func mergeCleansUpRunArtifactsAndPruneProtectsActiveRuns() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("cleanup-e2e-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let repo = tmp.appendingPathComponent("repo")
        let wtDir = tmp.appendingPathComponent("wts")
        try initGitRepo(at: repo)

        // Seed repo with historical merged planning files + a base source file.
        for dir in [
            "planning/tasks/done", "planning/tasks/pending", "planning/reviews",
            "planning/qa", "planning/plans", "planning/questions", "planning/feedback",
        ] {
            try fm.createDirectory(at: repo.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try "planning/run/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "base\n".write(to: repo.appendingPathComponent("app.txt"), atomically: true, encoding: .utf8)
        try "# Done 001\n".write(to: repo.appendingPathComponent("planning/tasks/done/001-old.md"), atomically: true, encoding: .utf8)
        try "VERDICT: pass\n".write(to: repo.appendingPathComponent("planning/reviews/2026-12-01-auto-review-1.md"), atomically: true, encoding: .utf8)
        try "# Old QA\n".write(to: repo.appendingPathComponent("planning/qa/001-old-spike.md"), atomically: true, encoding: .utf8)
        try "# Merged Plan\n".write(to: repo.appendingPathComponent("planning/plans/oldrun.md"), atomically: true, encoding: .utf8)
        try "# Open questions\n".write(to: repo.appendingPathComponent("planning/questions/oldrun.md"), atomically: true, encoding: .utf8)
        try "# Open questions\n\n## Q1 — Still open\n- Severity: blocking\nNeed answer\n".write(
            to: repo.appendingPathComponent("planning/questions/still-open.md"),
            atomically: true,
            encoding: .utf8
        )
        try "# Feedback\n".write(to: repo.appendingPathComponent("planning/feedback/oldrun.md"), atomically: true, encoding: .utf8)
        try "# Old single plan\n".write(to: repo.appendingPathComponent("planning/PLAN.md"), atomically: true, encoding: .utf8)
        try "# Old single feedback\n".write(to: repo.appendingPathComponent("planning/FEEDBACK.md"), atomically: true, encoding: .utf8)
        try "# Open questions\n".write(to: repo.appendingPathComponent("planning/QUESTIONS.md"), atomically: true, encoding: .utf8)
        _ = try ProcessRunner.git(["add", "-A"], cwd: repo)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "initial"], cwd: repo)

        let prevCwd = fm.currentDirectoryPath
        _ = fm.changeCurrentDirectoryPath(repo.path)
        defer { _ = fm.changeCurrentDirectoryPath(prevCwd) }

        // 1. Create two parallel runs: `merged` (will merge) and `active` (stays active during prune).
        #expect(try RunsManager.ensureRun(slug: "merged", maxSlots: 2, worktreeDir: wtDir.path) == 0)
        #expect(try RunsManager.ensureRun(slug: "active", maxSlots: 2, worktreeDir: wtDir.path) == 0)

        let wtMerged = try #require(try RunsManager.worktreeURL(forRun: "merged", startDir: repo))
        try "shipped\n".write(to: wtMerged.appendingPathComponent("shipped.txt"), atomically: true, encoding: .utf8)
        try "# Merged Plan\n".write(to: wtMerged.appendingPathComponent("planning/plans/merged.md"), atomically: true, encoding: .utf8)
        try "# Open questions\n".write(to: wtMerged.appendingPathComponent("planning/questions/merged.md"), atomically: true, encoding: .utf8)
        try "# Feedback\n".write(to: wtMerged.appendingPathComponent("planning/feedback/merged.md"), atomically: true, encoding: .utf8)
        try "# merged-01 — Task\nVerification: spike (planning/qa/merged-01-spike.md)\n".write(
            to: wtMerged.appendingPathComponent("planning/tasks/done/merged-01-task.md"),
            atomically: true,
            encoding: .utf8
        )
        try "# Spike\n".write(to: wtMerged.appendingPathComponent("planning/qa/merged-01-spike.md"), atomically: true, encoding: .utf8)
        let revRel = "planning/reviews/2026-12-29-merged-review-1.md"
        try "VERDICT: pass\n\n## Sign-off Brief\nReady.\n".write(to: wtMerged.appendingPathComponent(revRel), atomically: true, encoding: .utf8)
        try (revRel + "\n").write(to: wtMerged.appendingPathComponent("planning/run/base-auto-merged.review-file"), atomically: true, encoding: .utf8)
        _ = try ProcessRunner.git(["add", "-A"], cwd: wtMerged)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "merged work"], cwd: wtMerged)

        // Merge `merged`: real code lands on main, all `merged` planning artifacts are automatically cleaned up!
        #expect(try RunsManager.merge(slug: "merged", noChecks: true, allowUnreviewed: false, deleteWorktree: false) == 0)
        #expect(fm.fileExists(atPath: repo.appendingPathComponent("shipped.txt").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/plans/merged.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/questions/merged.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/feedback/merged.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/tasks/done/merged-01-task.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/qa/merged-01-spike.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent(revRel).path))

        // History is still preserved in Git log (side-branch commits require --full-history).
        let hist = try ProcessRunner.git(["log", "--full-history", "--oneline", "--", "planning/plans/merged.md"], cwd: repo, check: true).stdout
        #expect(!hist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        // 2. Seed 12 old archives + test archive retention (keep 10) and cleanRun `.review-file` naming bug fix.
        let archDir = repo.appendingPathComponent("planning/run/archive")
        try fm.createDirectory(at: archDir, withIntermediateDirectories: true)
        for i in 1...12 {
            let entry = archDir.appendingPathComponent(String(format: "202612%02d-1000-run-%02d", i, i))
            try fm.createDirectory(at: entry, withIntermediateDirectories: true)
            let dt = Date(timeIntervalSince1970: 1_700_000_000 + Double(i * 100))
            try fm.setAttributes([.modificationDate: dt], ofItemAtPath: entry.path)
        }
        // Test cleanRun names archive from `base-auto-20261229-1200`, NOT `base-auto-20261229-1200.review-file`.
        let runDir = repo.appendingPathComponent("planning/run")
        try "log line\n".write(to: runDir.appendingPathComponent("run.log"), atomically: true, encoding: .utf8)
        let baseMain = runDir.appendingPathComponent("base-auto-20261229-1200")
        let baseRevFile = runDir.appendingPathComponent("base-auto-20261229-1200.review-file")
        try "abc\n".write(to: baseMain, atomically: true, encoding: .utf8)
        try "planning/reviews/r.md\n".write(to: baseRevFile, atomically: true, encoding: .utf8)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: baseRevFile.path)
        #expect(try CoreCommands.cleanRun(projectRoot: repo) == 0)

        let remainingArchives = (try fm.contentsOfDirectory(atPath: archDir.path)).sorted()
        #expect(remainingArchives.count == PlanningCleanup.defaultArchiveRetention)
        #expect(remainingArchives.contains { $0.hasSuffix("-auto-20261229-1200") })
        #expect(!remainingArchives.contains { $0.contains(".review-file") })

        // 3. Test historical `prune`: protects active run files, skips questions file with open questions, never auto-commits.
        let (_, commonDir) = try RunsManager.getRepoTopology(startDir: repo)
        // Put an `active` file on main to verify active-slug protection.
        try "# Active Done\n".write(to: repo.appendingPathComponent("planning/tasks/done/active-01-x.md"), atomically: true, encoding: .utf8)

        let dry = try PlanningCleanup.pruneHistoricalPlanning(mainRoot: repo, commonDir: commonDir, dryRun: true)
        #expect(dry.removedPlanningFiles.contains("planning/tasks/done/001-old.md"))
        #expect(!dry.removedPlanningFiles.contains("planning/tasks/done/active-01-x.md"))
        #expect(dry.skippedWithOpenQuestions.contains { $0.contains("still-open.md") })
        #expect(fm.fileExists(atPath: repo.appendingPathComponent("planning/tasks/done/001-old.md").path))

        let real = try PlanningCleanup.pruneHistoricalPlanning(mainRoot: repo, commonDir: commonDir, dryRun: false)
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/tasks/done/001-old.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/reviews/2026-12-01-auto-review-1.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/qa/001-old-spike.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/plans/oldrun.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/questions/oldrun.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/feedback/oldrun.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/PLAN.md").path))
        #expect(!fm.fileExists(atPath: repo.appendingPathComponent("planning/FEEDBACK.md").path))
        // Protected items remain untouched:
        #expect(fm.fileExists(atPath: repo.appendingPathComponent("planning/tasks/done/active-01-x.md").path))
        #expect(fm.fileExists(atPath: repo.appendingPathComponent("planning/questions/still-open.md").path))
        #expect(fm.fileExists(atPath: repo.appendingPathComponent("planning/QUESTIONS.md").path))
        #expect(real.removedPlanningFiles.count == 8)

        // Cleanup remaining slot.
        #expect(try RunsManager.clean(slug: "active", deleteWorktree: true, force: true) == 0)
    }

    @Test func doctorDetectsInstalledClaudePlugins() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("claude-plugins-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp.appendingPathComponent("plugins"), withIntermediateDirectories: true)

        try """
        {
          "version": 2,
          "plugins": {
            "xcode-integration@xcode": [
              { "scope": "user", "version": "1.0.0" }
            ]
          }
        }
        """.write(to: tmp.appendingPathComponent("plugins/installed_plugins.json"), atomically: true, encoding: .utf8)

        let env = ["CLAUDE_CONFIG_DIR": tmp.path]
        #expect(Doctor.claudePluginInstalledVersion(name: "xcode-integration", environment: env) == "1.0.0")
        #expect(Doctor.claudePluginInstalledVersion(name: "missing-plugin", environment: env) == nil)

        // Fallback to settings.json `enabledPlugins` when installed_plugins.json is absent.
        let tmp2 = fm.temporaryDirectory.appendingPathComponent("claude-settings-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp2) }
        try fm.createDirectory(at: tmp2, withIntermediateDirectories: true)
        try """
        {
          "enabledPlugins": {
            "xcode-integration@xcode": true,
            "disabled-one@market": false
          }
        }
        """.write(to: tmp2.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)

        let env2 = ["CLAUDE_CONFIG_DIR": tmp2.path]
        #expect(Doctor.claudePluginInstalledVersion(name: "xcode-integration", environment: env2) == "")
        #expect(Doctor.claudePluginInstalledVersion(name: "disabled-one", environment: env2) == nil)
    }

    @Test func updateDelegatesSyncToNewlyVendoredLauncher() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("update-delegate-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }

        let proj = tmp.appendingPathComponent("proj")
        let fakeHarness = tmp.appendingPathComponent("fake-harness")
        try initGitRepo(at: proj)
        try initGitRepo(at: fakeHarness)

        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("bin"), to: fakeHarness.appendingPathComponent("bin"))
        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("core"), to: fakeHarness.appendingPathComponent("core"))
        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("LICENSE"), to: fakeHarness.appendingPathComponent("LICENSE"))
        try fm.copyItem(at: Self.harnessRoot.appendingPathComponent("README.md"), to: fakeHarness.appendingPathComponent("README.md"))

        // Replace bin/harness in fakeHarness with a stub that reports --version and records delegated `sync` calls.
        let marker = tmp.appendingPathComponent("delegated-sync.txt")
        try """
        #!/bin/sh
        if [ "${1:-}" = "--version" ]; then
            echo "v9.9.9-test"
            exit 0
        fi
        if [ "${1:-}" = "sync" ]; then
            printf 'delegated:%s\\n' "$HARNESS_PROJECT_ROOT" > "\(marker.path)"
            exit 0
        fi
        exit 0
        """.write(to: fakeHarness.appendingPathComponent("bin/harness"), atomically: true, encoding: .utf8)
        try PlatformUtils.setExecutable(fakeHarness.appendingPathComponent("bin/harness"))

        _ = try ProcessRunner.git(["add", "-A"], cwd: fakeHarness)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "fake v9.9.9"], cwd: fakeHarness)

        // Bootstrap project with real harness first, then update from fakeHarness.
        #expect(try InitManager.run(options: .init(
            stack: "none",
            projectName: "DelegateApp",
            harnessDir: Self.harnessRoot,
            projectRoot: proj
        )) == 0)

        #expect(try UpdateManager.update(
            options: .init(fromDir: fakeHarness.path, force: true, noDoctor: true),
            projectRoot: proj
        ) == 0)

        #expect(fm.fileExists(atPath: marker.path))
        let content = try String(contentsOf: marker, encoding: .utf8)
        #expect(content.contains(proj.standardizedFileURL.resolvingSymlinksInPath().path))
    }

    @Test func antigravityMcpSyncDriftDisabledAndProtectedPaths() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("agy-mcp-sync-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let proj = tmp.appendingPathComponent("proj")
        try initGitRepo(at: proj)

        // 1. Initialize with ios-swift stack -> generates portable per-project
        // .agents/plugins/harness-agydemo/{plugin.json,mcp_config.json} containing both `harness` and stack MCP `sosumi`.
        #expect(try InitManager.run(options: .init(
            stack: "ios-swift",
            projectName: "AgyDemo",
            harnessDir: Self.harnessRoot,
            projectRoot: proj
        )) == 0)

        let pluginDirURL = proj.appendingPathComponent(".agents/plugins/harness-agydemo")
        let pluginJSONURL = pluginDirURL.appendingPathComponent("plugin.json")
        let mcpConfigURL = pluginDirURL.appendingPathComponent("mcp_config.json")
        #expect(fm.fileExists(atPath: pluginJSONURL.path))
        #expect(fm.fileExists(atPath: mcpConfigURL.path))
        #expect(!fm.fileExists(atPath: proj.appendingPathComponent(".agents/plugins/harness").path))

        let pluginDoc = try HarnessConfig.loadJSONObject(at: pluginJSONURL)
        #expect((pluginDoc["name"] as? String) == "harness-agydemo")
        #expect((pluginDoc["displayName"] as? String) == "Agent Harness (AgyDemo)")

        let mcpRaw = try String(contentsOf: mcpConfigURL, encoding: .utf8)
        // Must stay portable: no hardcoded absolute project path or /Users/ path.
        #expect(!mcpRaw.contains(proj.path))
        #expect(!mcpRaw.contains("/Users/"))

        let mcpDoc = try HarnessConfig.loadJSONObject(at: mcpConfigURL)
        let servers = try #require(mcpDoc["mcpServers"] as? [String: [String: Any]])
        let harnessSrv = try #require(servers["harness"])
        #expect((harnessSrv["command"] as? String) == "sh")
        #expect((harnessSrv["args"] as? [String]) == ["${PLUGIN_ROOT}/../../../.harness/bin/harness", "mcp", "--repo", "${PLUGIN_ROOT}/../../.."])
        #expect((harnessSrv["cwd"] as? String) == "${PLUGIN_ROOT}/../../..")

        let sosumiSrv = try #require(servers["sosumi"])
        #expect((sosumiSrv["url"] as? String) == "https://sosumi.ai/mcp")

        // 2. Custom project MCP server without explicit `antigravity` block derives cleanly from `claude`.
        let manifestURL = proj.appendingPathComponent("harness.json")
        var manifest = try HarnessConfig.loadJSONObject(at: manifestURL)
        manifest["mcpServers"] = [
            "custom-http": [
                "claude": ["type": "http", "url": "https://docs.example.com/mcp"],
            ],
            "custom-stdio": [
                "claude": ["command": "npx", "args": ["-y", "example-mcp"]],
            ],
        ]
        try PlatformUtils.prettyJSON(manifest, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)

        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)
        let updatedMcp = try HarnessConfig.loadJSONObject(at: mcpConfigURL)
        let updatedServers = try #require(updatedMcp["mcpServers"] as? [String: [String: Any]])
        #expect((updatedServers["custom-http"]?["url"] as? String) == "https://docs.example.com/mcp")
        #expect((updatedServers["custom-stdio"]?["command"] as? String) == "npx")
        #expect((updatedServers["custom-stdio"]?["args"] as? [String]) == ["-y", "example-mcp"])
        #expect((updatedServers["custom-stdio"]?["cwd"] as? String) == "${PLUGIN_ROOT}/../../..")

        // 3. `sync --check` passes when clean and catches drift in both plugin.json and mcp_config.json.
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 0)

        try "{}\n".write(to: mcpConfigURL, atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 1)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 0)

        try "{}\n".write(to: pluginJSONURL, atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 1)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)

        // 4. Protected path guardrails in .claude/automation-settings.json, .claude/settings.json, opencode.json, and verifyPaths.
        let autoSettings = try String(contentsOf: proj.appendingPathComponent(".claude/automation-settings.json"), encoding: .utf8)
        #expect(autoSettings.contains("Edit(/.agents/plugins/**)"))
        #expect(autoSettings.contains("Write(/.agents/plugins/**)"))
        #expect(autoSettings.contains("Edit(/.agents/mcp_config.json)"))
        #expect(autoSettings.contains("Write(/.agents/mcp_config.json)"))

        let claudeSettings = try String(contentsOf: proj.appendingPathComponent(".claude/settings.json"), encoding: .utf8)
        #expect(claudeSettings.contains("Edit(/.agents/plugins/**)"))

        let opencodeJSON = try String(contentsOf: proj.appendingPathComponent("opencode.json"), encoding: .utf8)
        #expect(opencodeJSON.contains("*.agents/plugins/*"))
        #expect(opencodeJSON.contains("*.agents/mcp_config.json"))

        let cfg = try HarnessConfig.loadMerged(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"))
        #expect(try cfg.verifyPaths(role: "executor", taskFile: "", paths: [".agents/plugins/harness-agydemo/mcp_config.json"]) == [".agents/plugins/harness-agydemo/mcp_config.json"])
        #expect(try cfg.verifyPaths(role: "executor", taskFile: "", paths: [".agents/plugins/harness-agydemo/plugin.json"]) == [".agents/plugins/harness-agydemo/plugin.json"])
        #expect(try cfg.verifyPaths(role: "tester", taskFile: "", paths: [".agents/plugins/harness-agydemo/mcp_config.json"]) == [".agents/plugins/harness-agydemo/mcp_config.json"])

        // 4b. Legacy un-namespaced `.agents/plugins/harness/` directory is flagged by `--check` and removed by `sync`.
        let legacyDir = proj.appendingPathComponent(".agents/plugins/harness")
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try "{\"name\":\"harness\"}\n".write(to: legacyDir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try "{\"mcpServers\":{}}\n".write(to: legacyDir.appendingPathComponent("mcp_config.json"), atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 1)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)
        #expect(!fm.fileExists(atPath: legacyDir.path))
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 0)

        // 4c. Renaming `projectName` migrates to the new slugged plugin dir, cleans up the old managed dir,
        // and leaves unrelated user plugins in `.agents/plugins/` untouched.
        let customPluginDir = proj.appendingPathComponent(".agents/plugins/custom-tools")
        try fm.createDirectory(at: customPluginDir, withIntermediateDirectories: true)
        let customPluginJSON = customPluginDir.appendingPathComponent("plugin.json")
        try "{\"name\":\"custom-tools\",\"description\":\"User plugin\"}\n".write(to: customPluginJSON, atomically: true, encoding: .utf8)

        manifest["projectName"] = "AllEvents"
        try PlatformUtils.prettyJSON(manifest, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 1)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)
        #expect(!fm.fileExists(atPath: pluginDirURL.path))
        let renamedPluginDir = proj.appendingPathComponent(".agents/plugins/harness-allevents")
        let renamedPluginJSON = renamedPluginDir.appendingPathComponent("plugin.json")
        let renamedMcpJSON = renamedPluginDir.appendingPathComponent("mcp_config.json")
        #expect(fm.fileExists(atPath: renamedPluginJSON.path))
        #expect(fm.fileExists(atPath: renamedMcpJSON.path))
        let renamedDoc = try HarnessConfig.loadJSONObject(at: renamedPluginJSON)
        #expect((renamedDoc["name"] as? String) == "harness-allevents")
        #expect((renamedDoc["displayName"] as? String) == "Agent Harness (AllEvents)")
        #expect(fm.fileExists(atPath: customPluginJSON.path))
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 0)

        // 5. `disabledMcpServers` excludes specific servers and removes stale plugin files when all are disabled.
        manifest["mcpServers"] = [:]
        manifest["disabledMcpServers"] = ["sosumi"]
        try PlatformUtils.prettyJSON(manifest, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)
        let afterDisableSosumi = try HarnessConfig.loadJSONObject(at: renamedMcpJSON)
        let afterDisableServers = try #require(afterDisableSosumi["mcpServers"] as? [String: [String: Any]])
        #expect(afterDisableServers["harness"] != nil)
        #expect(afterDisableServers["sosumi"] == nil)

        // Disabling ALL servers flags stale plugin files in --check and removes them on sync.
        manifest["disabledMcpServers"] = ["harness", "sosumi"]
        try PlatformUtils.prettyJSON(manifest, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 1)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)
        #expect(!fm.fileExists(atPath: renamedMcpJSON.path))
        #expect(!fm.fileExists(atPath: renamedPluginJSON.path))
        #expect(fm.fileExists(atPath: customPluginJSON.path))
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 0)
    }

    @Test func mcpServerRepoRootFallbackDisabledManifestAndHeadlessAgyIsolation() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("mcp-fallback-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let proj = tmp.appendingPathComponent("proj")
        let wtDir = tmp.appendingPathComponent("wts")
        let nonGitCwd = tmp.appendingPathComponent("outside-git")
        try initGitRepo(at: proj)
        try fm.createDirectory(at: nonGitCwd, withIntermediateDirectories: true)

        #expect(try InitManager.run(options: .init(
            stack: "none",
            projectName: "FallbackApp",
            harnessDir: Self.harnessRoot,
            projectRoot: proj
        )) == 0)
        _ = try ProcessRunner.git(["add", "-A"], cwd: proj)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "initial"], cwd: proj)

        let resolvedProj = proj.standardizedFileURL.resolvingSymlinksInPath()
        let vendoredHarnessDir = resolvedProj.appendingPathComponent(".harness")

        var baseEnv = ProcessInfo.processInfo.environment
        baseEnv.removeValue(forKey: "HARNESS_PROJECT_ROOT")
        baseEnv.removeValue(forKey: "HARNESS_DIR")
        baseEnv.removeValue(forKey: "HARNESS_HEADLESS")

        // 1. When CWD is outside Git, fall back to $HARNESS_DIR/..
        var envWithHarnessDir = baseEnv
        envWithHarnessDir["HARNESS_DIR"] = vendoredHarnessDir.path
        let fromHarnessDir = MCPServer.resolveProjectRoot(
            explicitRepo: nil,
            environment: envWithHarnessDir,
            cwd: nonGitCwd
        )
        #expect(fromHarnessDir.path == resolvedProj.path)

        // 2. Explicit --repo overrides both non-git CWD and HARNESS_DIR (and normalizes subdirs to git root).
        let subDir = resolvedProj.appendingPathComponent("docs/spec")
        let fromExplicit = MCPServer.resolveProjectRoot(
            explicitRepo: subDir,
            environment: baseEnv,
            cwd: nonGitCwd
        )
        #expect(fromExplicit.path == resolvedProj.path)

        // 3. When CWD IS inside the git repo, CWD wins over an unrelated HARNESS_DIR.
        var envWithBadHarnessDir = baseEnv
        envWithBadHarnessDir["HARNESS_DIR"] = "/nonexistent/.harness"
        let fromCwd = MCPServer.resolveProjectRoot(
            explicitRepo: nil,
            environment: envWithBadHarnessDir,
            cwd: subDir
        )
        #expect(fromCwd.path == resolvedProj.path)

        // 4. Worktree slot guard: even without HARNESS_HEADLESS=1, a registered slot worktree is blocked.
        let prevCwd = fm.currentDirectoryPath
        _ = fm.changeCurrentDirectoryPath(resolvedProj.path)
        defer { _ = fm.changeCurrentDirectoryPath(prevCwd) }
        #expect(try RunsManager.ensureRun(slug: "isolated", maxSlots: 2, worktreeDir: wtDir.path) == 0)
        let slotWT = try #require(try RunsManager.worktreeURL(forRun: "isolated", startDir: resolvedProj))
        #expect(MCPServer.isHarnessSlotWorktree(slotWT))
        #expect(!MCPServer.isHarnessSlotWorktree(resolvedProj))

        let slotList = try #require(MCPServer.handleRequest(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            projectRoot: slotWT,
            environment: [:]
        ))
        let slotTools = ((slotList["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        #expect(slotTools.isEmpty)

        let slotCall = try #require(MCPServer.handleRequest(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "harness_status", "arguments": [:]]],
            projectRoot: slotWT,
            environment: [:]
        ))
        #expect(((slotCall["result"] as? [String: Any])?["isError"] as? Bool) == true)

        #expect(try RunsManager.clean(slug: "isolated", deleteWorktree: true, force: true) == 0)

        // 5. End-to-end compiled `harness mcp` binary from outside Git (using $HARNESS_DIR fallback and --repo)
        // and inside a headless `agy` session launched by AgentRunner.runHeadless.
        let candidateBinDirs = [
            Self.harnessRoot.appendingPathComponent("cli/.build/out/Products/Debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/arm64-apple-macosx/debug"),
            Self.harnessRoot.appendingPathComponent("cli/.build/x86_64-unknown-linux-gnu/debug"),
        ]
        let binDir = candidateBinDirs.first {
            fm.isExecutableFile(atPath: $0.appendingPathComponent("harness").path)
        }?.path ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().path
        let harnessBin = URL(fileURLWithPath: binDir).appendingPathComponent("harness")

        if fm.isExecutableFile(atPath: harnessBin.path) {
            let statusInput = [
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"harness_status","arguments":{}}}"#,
            ].joined(separator: "\n") + "\n"

            // 5a. Spawned from non-git CWD with HARNESS_DIR=<proj>/.harness (no HARNESS_PROJECT_ROOT).
            var fallbackEnv = ProcessInfo.processInfo.environment
            fallbackEnv.removeValue(forKey: "HARNESS_PROJECT_ROOT")
            fallbackEnv.removeValue(forKey: "HARNESS_HEADLESS")
            fallbackEnv["HARNESS_DIR"] = vendoredHarnessDir.path

            let resFallback = try ProcessRunner.run(
                executable: harnessBin.path,
                arguments: ["mcp"],
                cwd: nonGitCwd,
                environment: fallbackEnv,
                stdinData: Data(statusInput.utf8)
            )
            #expect(resFallback.succeeded)
            let fallbackLines = resFallback.stdout.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            #expect(fallbackLines.count == 2)
            let callObj = try #require((try JSONSerialization.jsonObject(with: Data(fallbackLines[1].utf8))) as? [String: Any])
            let callRes = try #require(callObj["result"] as? [String: Any])
            #expect((callRes["isError"] as? Bool) == false)
            let fallbackText = ((callRes["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            let fallbackPayload = try #require((try JSONSerialization.jsonObject(with: Data(fallbackText.utf8))) as? [String: Any])
            #expect((fallbackPayload["projectName"] as? String) == "FallbackApp")
            #expect((fallbackPayload["repoRoot"] as? String) == resolvedProj.path)

            // 5b. Spawned from non-git CWD with explicit `--repo <proj>` (no HARNESS_DIR, no HARNESS_PROJECT_ROOT).
            var repoFlagEnv = ProcessInfo.processInfo.environment
            repoFlagEnv.removeValue(forKey: "HARNESS_PROJECT_ROOT")
            repoFlagEnv.removeValue(forKey: "HARNESS_DIR")
            repoFlagEnv.removeValue(forKey: "HARNESS_HEADLESS")

            let resFlag = try ProcessRunner.run(
                executable: harnessBin.path,
                arguments: ["mcp", "--repo", resolvedProj.path],
                cwd: nonGitCwd,
                environment: repoFlagEnv,
                stdinData: Data(statusInput.utf8)
            )
            #expect(resFlag.succeeded)
            let flagLines = resFlag.stdout.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            #expect(flagLines.count == 2)
            let flagObj = try #require((try JSONSerialization.jsonObject(with: Data(flagLines[1].utf8))) as? [String: Any])
            let flagRes = try #require(flagObj["result"] as? [String: Any])
            #expect((flagRes["isError"] as? Bool) == false)
            let flagText = ((flagRes["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            let flagPayload = try #require((try JSONSerialization.jsonObject(with: Data(flagText.utf8))) as? [String: Any])
            #expect((flagPayload["projectName"] as? String) == "FallbackApp")
            #expect((flagPayload["repoRoot"] as? String) == resolvedProj.path)

            // 5c. Headless `agy` run launched by AgentRunner.runHeadless cannot access Designer MCP tools.
            let fakeBinDir = tmp.appendingPathComponent("fake-agy-bin")
            try fm.createDirectory(at: fakeBinDir, withIntermediateDirectories: true)
            let fakeAgy = fakeBinDir.appendingPathComponent("agy")
            let agyLog = tmp.appendingPathComponent("agy-headless.log")
            try """
            #!/bin/sh
            set -eu
            printf '{"jsonrpc":"2.0","id":1,"method":"tools/list"}\\n{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"harness_status","arguments":{}}}\\n' | "\(harnessBin.path)" mcp --repo "\(resolvedProj.path)"
            """.write(to: fakeAgy, atomically: true, encoding: .utf8)
            try PlatformUtils.setExecutable(fakeAgy)

            var agyEnv = ProcessInfo.processInfo.environment
            agyEnv.removeValue(forKey: "HARNESS_HEADLESS")
            agyEnv["PATH"] = "\(fakeBinDir.path):\(agyEnv["PATH"] ?? "/usr/bin:/bin")"

            let agyOK = AgentRunner.runHeadless(
                role: "executor",
                runner: "agy",
                model: "test-model",
                logURL: agyLog,
                prompt: "Implement task",
                tools: "",
                settingsFile: nil,
                cwd: resolvedProj,
                env: agyEnv
            )
            #expect(agyOK)
            let agyOut = try String(contentsOf: agyLog, encoding: .utf8)
            let agyLines = agyOut.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            #expect(agyLines.count == 2)
            let agyListObj = try #require((try JSONSerialization.jsonObject(with: Data(agyLines[0].utf8))) as? [String: Any])
            let agyTools = ((agyListObj["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
            #expect(agyTools.isEmpty)
            let agyCallObj = try #require((try JSONSerialization.jsonObject(with: Data(agyLines[1].utf8))) as? [String: Any])
            #expect(((agyCallObj["result"] as? [String: Any])?["isError"] as? Bool) == true)
        }

        // 6. `disabledMcpServers: ["harness"]` disables tools at runtime even if MCP is invoked directly.
        let manifestURL = resolvedProj.appendingPathComponent("harness.json")
        var manifest = try HarnessConfig.loadJSONObject(at: manifestURL)
        manifest["disabledMcpServers"] = ["harness"]
        try PlatformUtils.prettyJSON(manifest, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)

        #expect(MCPServer.isDisabledInManifest(projectRoot: resolvedProj))
        let disabledList = try #require(MCPServer.handleRequest(
            ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
            projectRoot: resolvedProj,
            environment: [:]
        ))
        let disabledTools = ((disabledList["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        #expect(disabledTools.isEmpty)

        let disabledCall = try #require(MCPServer.handleRequest(
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "harness_status", "arguments": [:]]],
            projectRoot: resolvedProj,
            environment: [:]
        ))
        #expect(((disabledCall["result"] as? [String: Any])?["isError"] as? Bool) == true)
    }

    @Test func codexAndGeminiMcpSyncDriftDisabledBackupsAndProtectedPaths() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("codex-gemini-mcp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let proj = tmp.appendingPathComponent("proj")
        try initGitRepo(at: proj)

        // Seed pre-existing .codex/config.toml and .gemini/settings.json to verify first-adoption backups.
        try fm.createDirectory(at: proj.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try fm.createDirectory(at: proj.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        try "# old codex\n".write(to: proj.appendingPathComponent(".codex/config.toml"), atomically: true, encoding: .utf8)
        try "{\"old\": true}\n".write(to: proj.appendingPathComponent(".gemini/settings.json"), atomically: true, encoding: .utf8)

        #expect(try InitManager.run(options: .init(
            stack: "ios-swift",
            projectName: "MultiAgentApp",
            harnessDir: Self.harnessRoot,
            projectRoot: proj
        )) == 0)

        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".codex/config.toml.pre-harness.bak").path))
        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".gemini/settings.json.pre-harness.bak").path))

        let codexURL = proj.appendingPathComponent(".codex/config.toml")
        let geminiURL = proj.appendingPathComponent(".gemini/settings.json")
        #expect(fm.fileExists(atPath: codexURL.path))
        #expect(fm.fileExists(atPath: geminiURL.path))

        // 1. Verify Codex TOML schema (harness stdio + env_vars forwarding + sosumi Streamable HTTP).
        let codexTOML = try String(contentsOf: codexURL, encoding: .utf8)
        #expect(codexTOML.contains("[mcp_servers.harness]"))
        #expect(codexTOML.contains("command = \".harness/bin/harness\""))
        #expect(codexTOML.contains("args = [\"mcp\"]"))
        #expect(codexTOML.contains("env_vars = [\"HARNESS_HEADLESS\", \"HARNESS_AGENT_ROLE\", \"HARNESS_PROJECT_ROOT\", \"HARNESS_BIN_DIR\"]"))
        #expect(codexTOML.contains("[mcp_servers.sosumi]"))
        #expect(codexTOML.contains("url = \"https://sosumi.ai/mcp\""))

        // 2. Verify Gemini CLI JSON schema (harness stdio + sosumi `httpUrl`).
        let geminiDoc = try HarnessConfig.loadJSONObject(at: geminiURL)
        let geminiServers = try #require(geminiDoc["mcpServers"] as? [String: [String: Any]])
        #expect((geminiServers["harness"]?["command"] as? String) == ".harness/bin/harness")
        #expect((geminiServers["harness"]?["args"] as? [String]) == ["mcp"])
        #expect((geminiServers["sosumi"]?["httpUrl"] as? String) == "https://sosumi.ai/mcp")

        // 3. Custom project MCP servers derive cleanly into both Codex and Gemini configs.
        let manifestURL = proj.appendingPathComponent("harness.json")
        var manifest = try HarnessConfig.loadJSONObject(at: manifestURL)
        manifest["mcpServers"] = [
            "docs-api": [
                "claude": [
                    "type": "http",
                    "url": "https://docs.example.com/mcp",
                    "headers": ["X-Team": "core"],
                ],
            ],
            "local-helper": [
                "claude": [
                    "command": "npx",
                    "args": ["-y", "helper-mcp"],
                ],
            ],
        ]
        try PlatformUtils.prettyJSON(manifest, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)

        let updatedCodex = try String(contentsOf: codexURL, encoding: .utf8)
        #expect(updatedCodex.contains("[mcp_servers.docs-api]"))
        #expect(updatedCodex.contains("url = \"https://docs.example.com/mcp\""))
        #expect(updatedCodex.contains("http_headers = { X-Team = \"core\" }"))
        #expect(updatedCodex.contains("[mcp_servers.local-helper]"))
        #expect(updatedCodex.contains("command = \"npx\""))

        let updatedGemini = try HarnessConfig.loadJSONObject(at: geminiURL)
        let updatedGeminiServers = try #require(updatedGemini["mcpServers"] as? [String: [String: Any]])
        #expect((updatedGeminiServers["docs-api"]?["httpUrl"] as? String) == "https://docs.example.com/mcp")
        #expect((updatedGeminiServers["local-helper"]?["command"] as? String) == "npx")

        // 4. `sync --check` catches drift in both .codex/config.toml and .gemini/settings.json.
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 0)

        try "# drifted\n".write(to: codexURL, atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 1)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)

        try "{}\n".write(to: geminiURL, atomically: true, encoding: .utf8)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 1)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)

        // 5. Guardrails protect .codex/** and .gemini/** across Claude, OpenCode, and verifyPaths.
        let autoSettings = try String(contentsOf: proj.appendingPathComponent(".claude/automation-settings.json"), encoding: .utf8)
        #expect(autoSettings.contains("Edit(/.codex/**)"))
        #expect(autoSettings.contains("Write(/.codex/**)"))
        #expect(autoSettings.contains("Edit(/.gemini/**)"))
        #expect(autoSettings.contains("Write(/.gemini/**)"))

        let opencodeJSON = try String(contentsOf: proj.appendingPathComponent("opencode.json"), encoding: .utf8)
        #expect(opencodeJSON.contains("*.codex/*"))
        #expect(opencodeJSON.contains("*.gemini/*"))

        let cfg = try HarnessConfig.loadMerged(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"))
        #expect(try cfg.verifyPaths(role: "executor", taskFile: "", paths: [".codex/config.toml", ".gemini/settings.json"]) == [".codex/config.toml", ".gemini/settings.json"])
        #expect(try cfg.verifyPaths(role: "tester", taskFile: "", paths: [".codex/config.toml", ".gemini/settings.json"]) == [".codex/config.toml", ".gemini/settings.json"])

        // 6. Disabling all MCP servers flags stale .codex/config.toml & .gemini/settings.json and removes them on sync.
        manifest["mcpServers"] = [:]
        manifest["disabledMcpServers"] = ["harness", "sosumi"]
        try PlatformUtils.prettyJSON(manifest, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)

        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 1)
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: false) == 0)
        #expect(!fm.fileExists(atPath: codexURL.path))
        #expect(!fm.fileExists(atPath: geminiURL.path))
        #expect(try SyncEngine.sync(projectRoot: proj, harnessDir: proj.appendingPathComponent(".harness"), checkOnly: true) == 0)
    }

    @Test func antigravityMultiProjectNoCollisionAndRepoIdentity() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("agy-multi-proj-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }

        let projA = tmp.appendingPathComponent("timall")
        let projB = tmp.appendingPathComponent("AllEvents")
        try initGitRepo(at: projA)
        try initGitRepo(at: projB)

        #expect(try InitManager.run(options: .init(
            stack: "none",
            projectName: "timall",
            harnessDir: Self.harnessRoot,
            projectRoot: projA
        )) == 0)
        #expect(try InitManager.run(options: .init(
            stack: "none",
            projectName: "AllEvents",
            harnessDir: Self.harnessRoot,
            projectRoot: projB
        )) == 0)

        let pluginDirA = projA.appendingPathComponent(".agents/plugins/harness-timall")
        let pluginDirB = projB.appendingPathComponent(".agents/plugins/harness-allevents")
        let docA = try HarnessConfig.loadJSONObject(at: pluginDirA.appendingPathComponent("plugin.json"))
        let docB = try HarnessConfig.loadJSONObject(at: pluginDirB.appendingPathComponent("plugin.json"))
        #expect((docA["name"] as? String) == "harness-timall")
        #expect((docA["displayName"] as? String) == "Agent Harness (timall)")
        #expect((docB["name"] as? String) == "harness-allevents")
        #expect((docB["displayName"] as? String) == "Agent Harness (AllEvents)")
        #expect((docA["name"] as? String) != (docB["name"] as? String))

        // Verify `${PLUGIN_ROOT}/../../..` resolves to each project's exact repo root even when CWD is the OTHER repo.
        let resolvedA = projA.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedB = projB.standardizedFileURL.resolvingSymlinksInPath()
        let expandedRepoB = pluginDirB.appendingPathComponent("../../..")
        let resolvedFromPluginRootB = MCPServer.resolveProjectRoot(
            explicitRepo: expandedRepoB,
            environment: [:],
            cwd: resolvedA
        )
        #expect(resolvedFromPluginRootB.path == resolvedB.path)

        // Verify harness_status returns distinct projectName & repoRoot for each repo.
        func statusIdentity(for root: URL) throws -> (String, String) {
            let resp = try #require(MCPServer.handleRequest([
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "harness_status", "arguments": [:]],
            ], projectRoot: root, environment: [:]))
            let result = try #require(resp["result"] as? [String: Any])
            let content = try #require(result["content"] as? [[String: Any]])
            let text = try #require(content.first?["text"] as? String)
            let payload = try #require((try JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])
            return (
                try #require(payload["projectName"] as? String),
                try #require(payload["repoRoot"] as? String)
            )
        }

        let idA = try statusIdentity(for: resolvedA)
        let idB = try statusIdentity(for: resolvedFromPluginRootB)
        #expect(idA.0 == "timall")
        #expect(idA.1 == resolvedA.path)
        #expect(idB.0 == "AllEvents")
        #expect(idB.1 == resolvedB.path)
    }
}
