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

    @Test func terminalStyleColorPolicyAndFormatting() {
        #expect(TerminalStyle.shouldUseColor(isTTY: true, environment: [:]) == true)
        #expect(TerminalStyle.shouldUseColor(isTTY: false, environment: [:]) == false)
        #expect(TerminalStyle.shouldUseColor(isTTY: true, environment: ["NO_COLOR": "1"]) == false)
        #expect(TerminalStyle.shouldUseColor(isTTY: true, environment: ["TERM": "dumb"]) == false)
        #expect(TerminalStyle.shouldUseColor(isTTY: false, environment: ["CLICOLOR_FORCE": "1"]) == true)
        #expect(TerminalStyle.shouldUseColor(isTTY: false, environment: ["FORCE_COLOR": "1"]) == true)
        #expect(TerminalStyle.shouldUseColor(isTTY: true, environment: ["CLICOLOR": "0"]) == false)
        #expect(TerminalStyle.shouldUseColor(isTTY: false, environment: ["NO_COLOR": "1", "CLICOLOR_FORCE": "1"]) == false)

        let plain = TerminalStyle.formatOrchestratorLog(timestamp: "12:34:56", runID: "auth", message: "Task 001 done", color: false)
        #expect(plain == "[12:34:56] [auth] Task 001 done")

        let styled = TerminalStyle.formatOrchestratorLog(timestamp: "12:34:56", runID: "auth", message: "Task 001 done", color: true)
        #expect(styled.contains("\u{001B}["))
        #expect(styled.contains("[12:34:56]"))
        #expect(styled.contains("[auth]"))
        #expect(styled.contains("Task 001 done"))

        let parsedPlain = TerminalStyle.formatPlainLogLine("[12:34:56] [auth] Review failed", color: true)
        #expect(parsedPlain.contains(TerminalStyle.redCode))
        #expect(parsedPlain.contains("Review failed"))
    }

    @Test func followLogRichEventsAndLatestDiscovery() throws {
        let initLine = #"{"type":"system","subtype":"init","model":"claude-sonnet-4-6"}"#
        #expect(CoreCommands.formatLogLine(initLine) == ["● session started (claude-sonnet-4-6)"])

        let errResult = #"{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"Exit code 1: compile failed"}]}}"#
        let errOut = CoreCommands.formatLogLine(errResult, color: true)
        #expect(errOut.count == 1)
        #expect(errOut[0].contains("✗ tool error:"))
        #expect(errOut[0].contains("compile failed"))
        #expect(errOut[0].contains(TerminalStyle.redCode))

        let geminiTool = #"{"type":"tool_use","tool_name":"Edit","parameters":{"file_path":"Sources/App.swift"}}"#
        let geminiColored = CoreCommands.formatLogLine(geminiTool, color: true)
        #expect(geminiColored.count == 1)
        #expect(geminiColored[0].contains(TerminalStyle.yellowCode))
        #expect(geminiColored[0].contains("Sources/App.swift"))

        let resultWithStats = #"{"type":"result","subtype":"success","result":"Shipped","duration_ms":12500,"total_cost_usd":0.14}"#
        let statsOut = CoreCommands.formatLogLine(resultWithStats, color: true)
        #expect(statsOut.count == 1)
        #expect(statsOut[0].contains("✓ DONE (success):"))
        #expect(statsOut[0].contains("12.5s"))
        #expect(statsOut[0].contains("$0.14"))

        let multiline = #"{"type":"assistant","message":{"content":[{"type":"text","text":"Line 1\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6"}]}}"#
        let compact = CoreCommands.formatLogLine(multiline, color: false, verbose: false)
        #expect(compact.count == 4)
        #expect(compact[3].contains("+2 more lines"))
        let full = CoreCommands.formatLogLine(multiline, color: false, verbose: true)
        #expect(full.count == 6)

        // Verify latestLogFile picks the newest .log file and ignores non-.log files.
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("latest-log-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

        let older = tmp.appendingPathComponent("plan.log")
        let newer = tmp.appendingPathComponent("task-001.log")
        let ignored = tmp.appendingPathComponent("notes.txt")
        try "old\n".write(to: older, atomically: true, encoding: .utf8)
        try "new\n".write(to: newer, atomically: true, encoding: .utf8)
        try "txt\n".write(to: ignored, atomically: true, encoding: .utf8)

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_100)
        let t3 = Date(timeIntervalSince1970: 1_700_000_200)
        try fm.setAttributes([.modificationDate: t1], ofItemAtPath: older.path)
        try fm.setAttributes([.modificationDate: t2], ofItemAtPath: newer.path)
        try fm.setAttributes([.modificationDate: t3], ofItemAtPath: ignored.path)

        #expect(CoreCommands.latestLogFile(in: tmp)?.lastPathComponent == "task-001.log")
        #expect(try CoreCommands.followLatestLog(logsDir: tmp, once: true, color: false) == 0)
    }

    @Test func antigravityProjectSlugSanitization() {
        #expect(SyncEngine.antigravityProjectSlug("AllEvents") == "allevents")
        #expect(SyncEngine.antigravityProjectSlug("timall") == "timall")
        #expect(SyncEngine.antigravityProjectSlug("My Cool App 2.0!") == "my-cool-app-2-0")
        #expect(SyncEngine.antigravityProjectSlug("___foo---bar___") == "foo-bar")
        #expect(SyncEngine.antigravityProjectSlug("   !!!") == "project")
        #expect(SyncEngine.antigravityPluginName(for: "AllEvents") == "harness-allevents")
        #expect(SyncEngine.antigravityPluginRelDir(for: "AllEvents") == ".agents/plugins/harness-allevents")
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
        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".agents/plugins/harness-demoapp/plugin.json").path))
        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".agents/plugins/harness-demoapp/mcp_config.json").path))
        #expect(!fm.fileExists(atPath: proj.appendingPathComponent(".agents/plugins/harness").path))
        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".codex/config.toml").path))
        #expect(fm.fileExists(atPath: proj.appendingPathComponent(".gemini/settings.json").path))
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
