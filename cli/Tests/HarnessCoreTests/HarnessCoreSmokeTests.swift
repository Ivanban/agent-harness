import Foundation
import Testing
@testable import HarnessCore

@Suite("HarnessCore Unit & Integration")
struct HarnessCoreTests {
    @Test func globMatchingAndRoleVerification() throws {
        #expect(HarnessConfig.matchGlob(path: "docs/spec/auth.md", pattern: "docs/spec/**"))
        #expect(HarnessConfig.matchGlob(path: "docs/spec", pattern: "docs/spec/**"))
        #expect(HarnessConfig.matchGlob(path: "foo/bar/project.pbxproj", pattern: "**/project.pbxproj"))
        #expect(HarnessConfig.matchGlob(path: "project.pbxproj", pattern: "**/project.pbxproj"))
        #expect(!HarnessConfig.matchGlob(path: "src/app.swift", pattern: "docs/spec/**"))
    }

    @Test func arbiterParsesQuestionsAndVerdicts() {
        let md = """
        # Open Questions

        ## Q1: Auth token expiry
        - Severity: blocking
        Should refresh tokens rotate?

        ```markdown
        ## Q99: Inside fence ignored
        Severity: wording
        ```

        ## Q2: Typo in spec header
        - **Severity:** wording
        Fix spelling of "calendar".
        """

        let secs = Arbiter.parseQuestions(md)
        #expect(secs.count == 2)
        #expect(secs[0].qid == "Q1")
        #expect(secs[0].severity == "blocking")
        #expect(secs[1].qid == "Q2")
        #expect(secs[1].severity == "wording")

        let report = Arbiter.parseReport("""
        VERDICT: needs-human

        ## Summary
        Ambiguous spec.

        ## Option 1: Rotate tokens
        Rotate on every refresh.

        ## Option 2: Reuse tokens
        Keep static refresh token.
        """)
        #expect(report.verdict == "needs-human")
        #expect(report.options.count == 2)
        #expect(report.options[0].title == "Rotate tokens")

        // Fail-safe: VERDICT: resolved without Answer/Citation downgrades to needs-human
        let unsupported = Arbiter.parseReport("VERDICT: resolved\n\n## Summary\nNo citation.\n")
        #expect(unsupported.verdict == "needs-human")

        let supported = Arbiter.parseReport("VERDICT: resolved\n\n## Citation\nSee docs/spec/auth.md#R1.\n")
        #expect(supported.verdict == "resolved")
    }

    @Test func qaResultsActiveRoundExtraction() {
        let qa = """
        # QA

        ## Results (Round 1)
        | # | Use case | Pass / Fail | Comments |
        | - | -------- | ----------- | -------- |
        | 1 | Login | fail | Broken |
        | 2 | Logout | pass | |

        ## Results (Round 2)
        | # | Use case | Pass / Fail | Comments |
        | - | -------- | ----------- | -------- |
        | 1 | Login | pass | Fixed |

        ## Added by review qa1-fix
        | # | Use case | Pass / Fail | Comments |
        | - | -------- | ----------- | -------- |
        | 3 | Edge case | | |
        """

        let rows = QAResults.activeRows(qa)
        #expect(rows == [
            .init(number: "1", result: "pass", hasComment: 1),
            .init(number: "3", result: "", hasComment: 0),
        ])
    }

    @Test func followLogFormatsStreamJSON() {
        let toolLine = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"src/App.swift"}}]}}"#
        #expect(CoreCommands.formatLogLine(toolLine) == ["→ Read src/App.swift"])

        let doneLine = #"{"type":"result","subtype":"success","result":"All tasks done"}"#
        #expect(CoreCommands.formatLogLine(doneLine) == ["DONE (success): All tasks done"])

        #expect(CoreCommands.formatLogLine("plain log line") == ["plain log line"])
    }

    @Test func sha256MatchesKnownVector() {
        #expect(SHA256.hex(string: "abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(SHA256.hex(string: "") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func initSyncUpdateAndRunsEndToEnd() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("harness-e2e-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        // Locate real agent-harness repo root from test file path.
        let harnessRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HarnessCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // cli
            .deletingLastPathComponent() // agent-harness

        let proj = tmp.appendingPathComponent("demo-app")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        _ = try ProcessRunner.git(["init", "-q", "-b", "main"], cwd: proj)
        _ = try ProcessRunner.git(["config", "user.email", "test@example.com"], cwd: proj)
        _ = try ProcessRunner.git(["config", "user.name", "Test"], cwd: proj)

        let initRC = try InitManager.run(options: .init(
            stack: "ios-swift",
            projectName: "DemoApp",
            harnessDir: harnessRoot,
            projectRoot: proj
        ))
        #expect(initRC == 0)
        #expect(fm.fileExists(atPath: proj.appendingPathComponent("harness.json").path))
        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".harness/.vendored.json").path))
        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".mcp.json").path))
        #expect(fm.fileExists(atPath: proj.appendingPathComponent("scripts/run-plan.sh").path))

        // Sync --check should pass cleanly.
        let checkRC = try SyncEngine.sync(
            projectRoot: proj,
            harnessDir: proj.appendingPathComponent(".harness"),
            checkOnly: true
        )
        #expect(checkRC == 0)

        // Load merged config & verify stackCLIs includes harness-ios.
        let cfg = try HarnessConfig.loadMerged(
            projectRoot: proj,
            harnessDir: proj.appendingPathComponent(".harness")
        )
        #expect(cfg.stackCLIs == ["harness-ios"])
        #expect(cfg.projectName == "DemoApp")
    }
}
