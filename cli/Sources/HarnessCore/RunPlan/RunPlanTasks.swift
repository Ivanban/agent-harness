import Foundation

public struct RunPlanStopError: Error {
    public let code: Int32
    public init(_ code: Int32 = 1) { self.code = code }
}

public final class RunPlanSession {
    public let repoRoot: URL
    public let harnessDir: URL
    public let config: HarnessConfig
    public var env: [String: String]

    public let runID: String
    public let slotID: String
    public let projectName: String
    public let displayProject: String
    public let qaTarget: String
    public let automationDoc: String
    public let qaFormatDoc: String
    public let stackAutoNote: String
    public let runCmdPrefix: String

    public let runDir: URL
    public let arbiterDir: URL
    public let designBrief: URL
    public let pendingDir: URL
    public let doneDir: URL
    public let planFileRel: String
    public let questionsRel: String
    public let feedbackRel: String
    public let statusFile: URL
    public let claudeAutoSettings: URL
    public let claudeSpecSettings: URL

    public let plannerTools: String
    public let reviewerTools: String
    public let plannerRunner: String
    public let plannerModel: String
    public let reviewerRunner: String
    public let reviewerModel: String
    public let arbiterRunner: String
    public let arbiterModel: String
    public let executorRunner: String
    public let executorModel: String
    public let testerRunner: String
    public let testerModel: String
    public let escalationRunner: String
    public let escalationModel: String
    public let maxAttempts: Int
    public let maxReviewRounds: Int

    public var baseFile: URL?
    public var planRetries = 0
    public var qaAutoResumed = 0
    public var signoffAutoResumed = 0
    public var heldStageLock: String?

    public init(
        repoRoot: URL,
        harnessDir: URL,
        config: HarnessConfig,
        env: [String: String]
    ) throws {
        self.repoRoot = repoRoot
        self.harnessDir = harnessDir
        self.config = config
        self.env = env

        self.runID = env["HARNESS_RUN_ID"] ?? ""
        self.slotID = env["HARNESS_SLOT"] ?? ""
        self.projectName = config.projectName
        self.qaTarget = config.qaTarget
        self.automationDoc = "\(config.harnessRelDir)/core/docs/AUTOMATION.md"
        self.qaFormatDoc = "\(config.harnessRelDir)/core/docs/QA-FORMAT.md"
        let stackAuto = config.stackAutomation.joined(separator: " ")
        self.stackAutoNote = stackAuto.isEmpty ? "" : " and \(stackAuto)"

        let shellDefaults = Dictionary(uniqueKeysWithValues: config.shellEnvPairs(environment: env))
        self.plannerTools = Self.nonEmpty(env["PLANNER_TOOLS"]) ?? shellDefaults["HARNESS_DEFAULT_PLANNER_TOOLS"] ?? ""
        self.reviewerTools = Self.nonEmpty(env["REVIEWER_TOOLS"]) ?? shellDefaults["HARNESS_DEFAULT_REVIEWER_TOOLS"] ?? ""

        self.runDir = repoRoot.appendingPathComponent("planning/run")
        self.arbiterDir = runDir.appendingPathComponent("arbiter")
        self.designBrief = runDir.appendingPathComponent("design-brief.md")
        self.pendingDir = repoRoot.appendingPathComponent("planning/tasks/pending")
        self.doneDir = repoRoot.appendingPathComponent("planning/tasks/done")

        if !runID.isEmpty {
            self.planFileRel = "planning/plans/\(runID).md"
            self.questionsRel = "planning/questions/\(runID).md"
            self.feedbackRel = "planning/feedback/\(runID).md"
            self.displayProject = "\(projectName)/\(runID)"
            self.runCmdPrefix = "scripts/run-plan.sh --run \(runID)"
        } else {
            self.planFileRel = "planning/PLAN.md"
            self.questionsRel = "planning/QUESTIONS.md"
            self.feedbackRel = "planning/FEEDBACK.md"
            self.displayProject = projectName
            self.runCmdPrefix = "scripts/run-plan.sh"
        }

        self.statusFile = runDir.appendingPathComponent("status.tsv")
        self.claudeAutoSettings = repoRoot.appendingPathComponent(".claude/automation-settings.json")
        self.claudeSpecSettings = repoRoot.appendingPathComponent(".claude/spec-editor-settings.json")

        self.plannerRunner = Self.nonEmpty(env["PLANNER_RUNNER"]) ?? "claude"
        self.plannerModel = Self.nonEmpty(env["PLANNER_MODEL"]) ?? ""
        self.reviewerRunner = Self.nonEmpty(env["REVIEWER_RUNNER"]) ?? "claude"
        self.reviewerModel = Self.nonEmpty(env["REVIEWER_MODEL"]) ?? ""
        self.arbiterRunner = Self.nonEmpty(env["ARBITER_RUNNER"]) ?? reviewerRunner
        self.arbiterModel = Self.nonEmpty(env["ARBITER_MODEL"]) ?? reviewerModel
        self.executorRunner = Self.nonEmpty(env["EXECUTOR_RUNNER"]) ?? "opencode"
        self.executorModel = Self.nonEmpty(env["EXECUTOR_MODEL"]) ?? ""
        self.testerRunner = Self.nonEmpty(env["TESTER_RUNNER"]) ?? "opencode"
        self.testerModel = Self.nonEmpty(env["TESTER_MODEL"]) ?? ""
        self.escalationRunner = Self.nonEmpty(env["ESCALATION_RUNNER"]) ?? executorRunner
        self.escalationModel = Self.nonEmpty(env["ESCALATION_MODEL"]) ?? executorModel
        self.maxAttempts = max(1, Int(env["MAX_ATTEMPTS"] ?? "3") ?? 3)
        self.maxReviewRounds = max(0, Int(env["MAX_REVIEW_ROUNDS"] ?? "2") ?? 2)

        let fm = FileManager.default
        try fm.createDirectory(at: runDir.appendingPathComponent("logs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: arbiterDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: statusFile.path) {
            _ = fm.createFile(atPath: statusFile.path, contents: nil)
        }
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    public var questionsURL: URL { repoRoot.appendingPathComponent(questionsRel) }
    public var planFileURL: URL { repoRoot.appendingPathComponent(planFileRel) }
    public var feedbackURL: URL { repoRoot.appendingPathComponent(feedbackRel) }

    // MARK: - Logging, Notifications & Lifecycle

    public func log(_ message: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let stamp = df.string(from: Date())
        let plainLine = runID.isEmpty ? "[\(stamp)] \(message)" : "[\(stamp)] [\(runID)] \(message)"
        let color = TerminalStyle.stdoutColorEnabled(environment: env)
        print(TerminalStyle.formatOrchestratorLog(timestamp: stamp, runID: runID, message: message, color: color))
        PlatformUtils.flushStdout()
        let logURL = runDir.appendingPathComponent("run.log")
        let data = Data((plainLine + "\n").utf8)
        if let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: logURL)
        }
    }

    public func notify(title: String, message: String) {
        log("NOTIFY [\(title)] \(message)")
        let color = TerminalStyle.stdoutColorEnabled(environment: env)
        print(TerminalStyle.formatNotifyBanner(title: title, message: message, color: color))
        PlatformUtils.flushStdout()
        #if os(macOS)
        if ProcessRunner.findExecutable("osascript", environment: env) != nil {
            let esc: (String) -> String = { $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
            let script = "display notification \"\(esc(message))\" with title \"\(esc(displayProject)): \(esc(title))\" sound name \"Glass\""
            _ = try? ProcessRunner.run(executable: "osascript", arguments: ["-e", script], environment: env)
        }
        #elseif os(Linux)
        if ProcessRunner.findExecutable("notify-send", environment: env) != nil {
            _ = try? ProcessRunner.run(executable: "notify-send", arguments: ["\(displayProject): \(title)", message], environment: env)
        }
        #endif
        if let topic = Self.nonEmpty(env["NTFY_TOPIC"]) {
            _ = try? ProcessRunner.run(
                executable: "curl",
                arguments: ["-s", "-H", "Title: \(displayProject): \(title)", "-d", message, "https://ntfy.sh/\(topic)"],
                environment: env
            )
        }
    }

    public func die(_ message: String) throws -> Never {
        notify(title: "Stopped", message: message)
        throw RunPlanStopError(1)
    }

    public func updateRunState(stage: String, task: String = "", attempt: Int = 0) {
        guard !runID.isEmpty else { return }
        let prev = FileManager.default.currentDirectoryPath
        _ = FileManager.default.changeCurrentDirectoryPath(repoRoot.path)
        defer { _ = FileManager.default.changeCurrentDirectoryPath(prev) }
        _ = try? RunsManager.updateState(
            slug: runID,
            stage: stage,
            task: task.isEmpty ? nil : task,
            attempt: attempt > 0 ? attempt : nil,
            pid: Int(PlatformUtils.currentPID())
        )
        refreshMirror()
    }

    public func refreshMirror() {
        guard !runID.isEmpty else { return }
        if let (mainRoot, commonDir) = try? RunsManager.getRepoTopology(startDir: repoRoot) {
            DesignerBridge.refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: runID)
        }
    }

    public func baseBranchName() -> String {
        if let (mainRoot, _) = try? RunsManager.getRepoTopology(startDir: repoRoot) {
            return RunsManager.defaultBaseBranch(mainRoot: mainRoot)
        }
        return "main"
    }

    public func noteWorktreeSpecEditIfParallel(changedPaths: [String]) {
        guard !runID.isEmpty else { return }
        let specChanged = changedPaths.filter {
            $0.hasPrefix("docs/spec/") || $0 == "docs/spec" || $0.hasPrefix("docs/design/") || $0 == "docs/design"
        }
        if !specChanged.isEmpty {
            log("Note: updated \(specChanged.joined(separator: ", ")) on auto/\(runID). Main branch ('\(baseBranchName())') will receive this on merge.")
        }
    }

    public func acquireStageLock(_ stage: String) throws {
        let (_, commonDir) = try RunsManager.getRepoTopology(startDir: repoRoot)
        let ok = try RunsManager.acquireLock(
            commonDir: commonDir,
            stage: stage,
            ownerPID: PlatformUtils.currentPID(),
            runID: runID.isEmpty ? "single" : runID
        )
        if !ok { try die("Could not acquire '\(stage)' stage lock.") }
        heldStageLock = stage
    }

    public func releaseStageLock() {
        guard let stage = heldStageLock else { return }
        if let (_, commonDir) = try? RunsManager.getRepoTopology(startDir: repoRoot) {
            try? RunsManager.releaseLock(commonDir: commonDir, stage: stage, ownerPID: PlatformUtils.currentPID())
        }
        heldStageLock = nil
    }

    public func cleanupOnExit() {
        releaseStageLock()
        if !runID.isEmpty {
            let prev = FileManager.default.currentDirectoryPath
            _ = FileManager.default.changeCurrentDirectoryPath(repoRoot.path)
            defer { _ = FileManager.default.changeCurrentDirectoryPath(prev) }
            _ = try? RunsManager.updateState(slug: runID, stage: nil, task: nil, attempt: nil, pid: 0)
            refreshMirror()
        }
    }

    // MARK: - Slot Environment Hook

    public func applySlotEnv() throws {
        guard !slotID.isEmpty, !config.slotEnvScript.isEmpty else { return }
        let scriptURL = repoRoot.appendingPathComponent(config.slotEnvScript)
        guard FileManager.default.fileExists(atPath: scriptURL.path) else { return }
        env["HARNESS_PROJECT_NAME"] = projectName
        env["HARNESS_RUN_ID"] = runID
        env["HARNESS_SLOT"] = slotID
        if Self.nonEmpty(env["HARNESS_SLOTS"]) == nil { env["HARNESS_SLOTS"] = "1" }

        let res = try ProcessRunner.run(executable: "/bin/sh", arguments: [scriptURL.path], cwd: repoRoot, environment: env)
        if !res.succeeded {
            PlatformUtils.writeStderr("error: slot environment hook failed: \(config.slotEnvScript)\n\(res.stderr)")
            throw RunPlanStopError(1)
        }
        applyShellExportLines(res.stdout)
    }

    public func refreshSlotEnv() {
        guard !slotID.isEmpty, !runID.isEmpty else { return }
        if let (_, commonDir) = try? RunsManager.getRepoTopology(startDir: repoRoot) {
            let slotsURL = commonDir.appendingPathComponent("harness-runs/slots.json")
            if let doc = try? HarnessConfig.loadJSONObject(at: slotsURL),
               let slots = doc["slots"] as? [String: [String: Any]] {
                let active = slots.values.filter { ($0["run"] as? String).map { !$0.isEmpty } ?? false }.count
                env["HARNESS_SLOTS"] = String(max(1, active))
            }
        }
        try? applySlotEnv()
    }

    private func applyShellExportLines(_ output: String) {
        for raw in output.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("export ") {
                let rest = String(line.dropFirst("export ".count))
                if let eq = rest.firstIndex(of: "=") {
                    let k = String(rest[..<eq]).trimmingCharacters(in: .whitespaces)
                    var v = String(rest[rest.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    if (v.hasPrefix("'") && v.hasSuffix("'")) || (v.hasPrefix("\"") && v.hasSuffix("\"")), v.count >= 2 {
                        v = String(v.dropFirst().dropLast())
                    }
                    env[k] = v
                }
            } else if line.hasPrefix("unset ") {
                let names = line.dropFirst("unset ".count).split(whereSeparator: \.isWhitespace).map(String.init)
                for n in names { env.removeValue(forKey: n) }
            }
        }
    }

    // MARK: - Questions & Task Parsing Helpers

    public func ensureQuestionsFile() {
        let fm = FileManager.default
        if fm.fileExists(atPath: questionsURL.path) { return }
        try? fm.createDirectory(at: questionsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tpl = harnessDir.appendingPathComponent("core/templates/QUESTIONS.md")
        if fm.fileExists(atPath: tpl.path) {
            try? fm.copyItem(at: tpl, to: questionsURL)
        } else {
            try? "# Open questions\n".write(to: questionsURL, atomically: true, encoding: .utf8)
        }
    }

    public func questionsSum() -> String {
        guard let text = try? String(contentsOf: questionsURL, encoding: .utf8) else { return SHA256.hex(string: "") }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var out = ""
        var buf = ""
        var inFence = false
        var inSec = false
        var isWording = false
        let wordingRegex = try! NSRegularExpression(pattern: #"severity:[*\s]*wording"#, options: .caseInsensitive)

        func flush() {
            if !buf.isEmpty && !isWording { out += buf }
            buf = ""; isWording = false
        }

        for line in lines {
            if line.hasPrefix("```") { inFence.toggle(); continue }
            if inFence { continue }
            if line.hasPrefix("## ") {
                flush()
                inSec = true
            }
            if inSec {
                buf += line + "\n"
                if wordingRegex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    isWording = true
                }
            } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                out += line + "\n"
            }
        }
        flush()
        return SHA256.hex(string: out)
    }

    public func wordingQuestionsCount() -> Int {
        guard let text = try? String(contentsOf: questionsURL, encoding: .utf8) else { return 0 }
        return Arbiter.parseQuestions(text).filter { $0.severity == "wording" }.count
    }

    public func wordingNote() -> String {
        let wc = wordingQuestionsCount()
        return wc > 0 ? " (Also: \(wc) wording-only spec note(s) in \(questionsRel) — run \(runCmdPrefix) answer to apply.)" : ""
    }

    public func getStatus(taskID: String) -> String {
        guard let text = try? String(contentsOf: statusFile, encoding: .utf8) else { return "" }
        var last = ""
        for line in text.components(separatedBy: "\n") {
            let parts = line.components(separatedBy: "\t")
            if parts.count >= 2 && parts[0] == taskID { last = parts[1] }
        }
        return last
    }

    public func setStatus(taskID: String, status: String, attempt: Int) {
        let line = "\(taskID)\t\(status)\t\(attempt)\n"
        if let fh = try? FileHandle(forWritingTo: statusFile) {
            fh.seekToEndOfFile()
            fh.write(Data(line.utf8))
            try? fh.close()
        } else {
            try? line.write(to: statusFile, atomically: true, encoding: .utf8)
        }
    }

    public func listStatus(_ wanted: String) -> [String] {
        guard let text = try? String(contentsOf: statusFile, encoding: .utf8) else { return [] }
        var latest: [String: String] = [:]
        var order: [String] = []
        for line in text.components(separatedBy: "\n") {
            let parts = line.components(separatedBy: "\t")
            if parts.count >= 2 && !parts[0].isEmpty {
                if latest[parts[0]] == nil { order.append(parts[0]) }
                latest[parts[0]] = parts[1]
            }
        }
        return order.filter { latest[$0] == wanted }
    }

    public func taskID(for fileURL: URL) -> String {
        let b = fileURL.lastPathComponent
        if !runID.isEmpty, b.hasPrefix("\(runID)-") {
            let rest = String(b.dropFirst(runID.count + 1))
            let digits = String(rest.prefix(while: \.isNumber))
            if !digits.isEmpty { return "\(runID)-\(digits)" }
        }
        if let first = b.first, first.isNumber {
            return String(b.prefix(while: \.isNumber))
        }
        let stem = b.hasSuffix(".md") ? String(b.dropLast(3)) : b
        let segs = stem.split(separator: "-").map(String.init)
        var out = ""
        for seg in segs {
            out = out.isEmpty ? seg : "\(out)-\(seg)"
            if !seg.isEmpty && seg.allSatisfy(\.isNumber) { return out }
        }
        return out
    }

    public func taskTitle(for fileURL: URL) -> String {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8),
              let first = text.components(separatedBy: "\n").first else { return "" }
        let regex = try! NSRegularExpression(pattern: #"^# [A-Za-z0-9_-]+[ \t]+[—-][ \t]+(.*)$"#)
        let ns = first as NSString
        if let m = regex.firstMatch(in: first, range: NSRange(location: 0, length: ns.length)) {
            return ns.substring(with: m.range(at: 1))
        }
        return ""
    }

    public func isDone(taskID id: String) -> Bool {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: doneDir.path) else { return false }
        return items.contains { $0.hasPrefix("\(id)-") && $0.hasSuffix(".md") }
    }

    public func taskDeps(for fileURL: URL) -> [String] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("Depends on:") {
                let raw = String(line.dropFirst("Depends on:".count))
                let tokRegex = try! NSRegularExpression(pattern: #"^([0-9]{2,}|[a-z0-9][a-z0-9-]*-[0-9]+)$"#)
                var deps: [String] = []
                for piece in raw.replacingOccurrences(of: ",", with: " ").split(whereSeparator: \.isWhitespace) {
                    let cleaned = piece.trimmingCharacters(in: CharacterSet(charactersIn: "`()"))
                    let ns = cleaned as NSString
                    if tokRegex.firstMatch(in: cleaned, range: NSRange(location: 0, length: ns.length)) != nil {
                        deps.append(cleaned)
                    }
                }
                return deps
            }
        }
        return []
    }

    public func listPendingTasks() -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return items.filter { url in
            let name = url.lastPathComponent
            guard name.hasSuffix(".md") else { return false }
            if !runID.isEmpty { return name.hasPrefix("\(runID)-") }
            return true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func nextTask() -> URL? {
        for f in listPendingTasks() {
            let id = taskID(for: f)
            let st = getStatus(taskID: id)
            if st == "blocked" || st == "failed" { continue }
            if taskDeps(for: f).allSatisfy({ isDone(taskID: $0) }) {
                return f
            }
        }
        return nil
    }

    public func qaFileRel() -> String {
        guard let text = try? String(contentsOf: planFileURL, encoding: .utf8) else { return "" }
        for line in text.components(separatedBy: "\n") where line.hasPrefix("QA:") {
            return String(line.dropFirst(3)).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`")))
        }
        return ""
    }

    public func qaRound() -> Int {
        let str = (try? String(contentsOf: runDir.appendingPathComponent("qa-round"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
        return Int(str) ?? 0
    }

    public func isSpikeTask(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        let regex = try! NSRegularExpression(pattern: #"(?m)^Verification:[ \t]*spike([ \t]|$|\()"#)
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    public func spikeQAFile(_ url: URL) -> String {
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            let regex = try! NSRegularExpression(pattern: #"(?m)^Verification:[ \t]*spike[ \t]*\(([^)]*)\)"#)
            let ns = text as NSString
            if let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
                let sq = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`")))
                if !sq.isEmpty { return sq }
            }
        }
        return qaFileRel()
    }

    public func deferredTesterID(_ url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let regex = try! NSRegularExpression(pattern: #"(?m)^Verification:[ \t]*unit[ \t]*\(tests:[ \t]*([A-Za-z0-9_-]+)\)"#)
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    public func isUITestTask(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        let regex = try! NSRegularExpression(pattern: #"(?m)^Verification:[ \t]*ui-test([ \t]|$|\()"#)
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    public func uiTestSuite(_ url: URL) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        let regex = try! NSRegularExpression(pattern: #"(?m)^Verification:[ \t]*ui-test[ \t]*\(([^)]*)\)"#)
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return "" }
        let raw = ns.substring(with: m.range(at: 1)).replacingOccurrences(of: "`", with: "")
        return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ",")
    }

    public func uiTestsSkipped(logURL: URL) -> Bool {
        guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return false }
        let pat = #"(skip(ping|ped)?[ \t:-]+(ui[ \t]+(test|suite)|no[ \t])|ui[ \t]+(test|suite)s?[ \t]+skipped|no[ \t]+(affected[ \t]+|matching[ \t]+)?(ui[ \t-]+(suites?|tests?|files?|changes?|impacting|related)|suites?[ \t]+(affected|matched|to run))|0[ \t]+(ui[ \t]+)?suites?)"#
        let regex = try! NSRegularExpression(pattern: pat, options: .caseInsensitive)
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    public func rangeHasVerification(reviewBase: String, kinds: [String]) -> Bool {
        guard !kinds.isEmpty else { return false }
        if kinds.contains("*") { return true }
        let pat = "^Verification:[ \\t]*(" + kinds.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|") + ")([ \\t]|$|\\()"
        let regex = try! NSRegularExpression(pattern: pat, options: .anchorsMatchLines)

        var candidates = Set<URL>(listPendingTasks())
        if !reviewBase.isEmpty,
           let diff = try? ProcessRunner.git(["diff", "--name-only", "\(reviewBase)..HEAD", "--", "planning/tasks/done", "planning/tasks/pending"], cwd: repoRoot, check: false) {
            for line in diff.stdout.components(separatedBy: "\n") where !line.isEmpty {
                candidates.insert(repoRoot.appendingPathComponent(line))
            }
        }
        for tf in candidates {
            if let text = try? String(contentsOf: tf, encoding: .utf8),
               regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                return true
            }
        }
        return false
    }

    // MARK: - Git & Path Guard Helpers

    public func ensureBranch() throws {
        let porcelain = try ProcessRunner.git(["status", "--porcelain"], cwd: repoRoot, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !porcelain.isEmpty {
            try die("Working tree not clean. Commit or stash first.")
        }
        var branch = try ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: repoRoot, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !branch.hasPrefix("auto/") {
            if !runID.isEmpty {
                branch = "auto/\(runID)"
            } else {
                let df = DateFormatter()
                df.dateFormat = "yyyyMMdd-HHmm"
                branch = "auto/\(df.string(from: Date()))"
            }
            let co = try ProcessRunner.git(["checkout", "-q", "-b", branch], cwd: repoRoot, check: false)
            if !co.succeeded { try die("Could not create branch \(branch).") }
            try "0\n".write(to: runDir.appendingPathComponent("review-round"), atomically: true, encoding: .utf8)
            try "0\n".write(to: runDir.appendingPathComponent("qa-round"), atomically: true, encoding: .utf8)
        }
        let bf = runDir.appendingPathComponent("base-\(branch.replacingOccurrences(of: "/", with: "-"))")
        baseFile = bf
        if !FileManager.default.fileExists(atPath: bf.path) {
            let head = try ProcessRunner.git(["rev-parse", "HEAD"], cwd: repoRoot, check: true)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            try (head + "\n").write(to: bf, atomically: true, encoding: .utf8)
        }
    }

    public func currentBaseCommit() -> String {
        if let bf = baseFile, let txt = try? String(contentsOf: bf, encoding: .utf8) {
            return txt.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let branch = try? ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: repoRoot, check: false)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
            let bf = runDir.appendingPathComponent("base-\(branch.replacingOccurrences(of: "/", with: "-"))")
            if let txt = try? String(contentsOf: bf, encoding: .utf8) {
                return txt.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return ""
    }

    public func changedPaths() throws -> [String] {
        try Arbiter.gitChangedPaths(cwd: repoRoot).filter { !$0.hasPrefix("planning/run/") && $0 != "planning/run" }
    }

    public func verifyChangedPaths(role: String, taskFileRel: String = "") throws -> (ok: Bool, output: String) {
        let paths = try changedPaths()
        let bad = try config.verifyPaths(role: role, taskFile: taskFileRel, paths: paths)
        if bad.isEmpty { return (true, "") }
        var msg = "error: \(role) modified forbidden path(s):\n"
        for p in bad { msg += "\(p)\n" }
        return (false, msg)
    }

    public func park(taskID id: String, status: String, reason: String, attempt: Int) {
        if FileManager.default.fileExists(atPath: questionsURL.path),
           let st = try? ProcessRunner.git(["status", "--porcelain", "--", questionsRel], cwd: repoRoot, check: false),
           !st.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try? ProcessRunner.git(["add", "--", questionsRel], cwd: repoRoot, check: false)
            _ = try? ProcessRunner.git(["commit", "-q", "-m", "Add questions from task \(id)", "--", questionsRel], cwd: repoRoot, check: false)
        }
        if let st = try? ProcessRunner.git(["status", "--porcelain"], cwd: repoRoot, check: false),
           !st.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try? ProcessRunner.git(["stash", "push", "-u", "-q", "-m", "auto: task \(id) \(status)"], cwd: repoRoot, check: false)
        }
        setStatus(taskID: id, status: status, attempt: attempt)
        log("Task \(id) \(status): \(reason)")
        refreshMirror()
    }

    public func commitTask(fileURL: URL, id: String, title: String, attempt: Int) throws {
        try FileManager.default.createDirectory(at: doneDir, withIntermediateDirectories: true)
        let rel = FileUtilities.relativePath(from: repoRoot, to: fileURL)
        let mv = try ProcessRunner.git(["mv", rel, "planning/tasks/done/"], cwd: repoRoot, check: false)
        let add = try ProcessRunner.git(["add", "-A"], cwd: repoRoot, check: false)
        let commit = try ProcessRunner.git(["commit", "-q", "-m", "Add implementation for task \(id). \(title) (automated run)"], cwd: repoRoot, check: false)
        if !mv.succeeded || !add.succeeded || !commit.succeeded {
            try die("Commit failed for task \(id).")
        }
        setStatus(taskID: id, status: "done", attempt: attempt)
        log("Task \(id) done")
        refreshMirror()
    }

    public func commitSpecChanges(message: String) throws {
        var targets: [String] = []
        let fm = FileManager.default
        if fm.fileExists(atPath: repoRoot.appendingPathComponent("docs/spec").path) { targets.append("docs/spec") }
        if fm.fileExists(atPath: questionsURL.path) { targets.append(questionsRel) }
        guard !targets.isEmpty else { return }
        let st = try ProcessRunner.git(["status", "--porcelain", "--"] + targets, cwd: repoRoot, check: false)
        if !st.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try ProcessRunner.git(["add", "--"] + targets, cwd: repoRoot, check: true)
            let c = try ProcessRunner.git(["commit", "-q", "-m", message, "--"] + targets, cwd: repoRoot, check: false)
            if !c.succeeded { try die("Failed to commit spec update (\(message)).") }
        }
    }

    @discardableResult
    public func commitApprovedChanges(before: [String: String], message: String) throws -> Bool {
        let after = try Arbiter.collectDisallowedState(allowGlobs: [], cwd: repoRoot)
        let changed = Set(before.keys).union(after.keys).sorted().filter { before[$0] != after[$0] }
        guard !changed.isEmpty else { return false }
        _ = try ProcessRunner.git(["add", "--"] + changed, cwd: repoRoot, check: true)
        let c = try ProcessRunner.git(["commit", "-q", "-m", message, "--"] + changed, cwd: repoRoot, check: false)
        if !c.succeeded { try die("Failed to commit approved changes (\(message)).") }
        noteWorktreeSpecEditIfParallel(changedPaths: changed)
        refreshMirror()
        return true
    }

    // MARK: - Interactive Developer & Arbiter Triage

    public enum DeveloperChoice { case retry, skip, quit }
    public enum ResolveOutcome { case applied, manual, skip, quit }
    public enum TriageStatus { case none, resolved, answered, skipped, quit }

    public func waitDeveloper(title: String, message: String) -> DeveloperChoice {
        notify(title: title, message: message)
        if !TTYIO.hasTTY(environment: env) {
            if env["HARNESS_NON_INTERACTIVE"] == "1" {
                log("Non-interactive mode; parking task and continuing independent tasks")
                return .skip
            } else {
                log("No interactive terminal (/dev/tty); stopping")
                return .quit
            }
        }
        while true {
            let ans = TTYIO.readLineTTY(prompt: "  [Enter] retry   [s] skip this task   [q] stop the run\n> ") ?? "q"
            switch ans.lowercased() {
            case "":  log("Developer: retry"); return .retry
            case "s": log("Developer: skip"); return .skip
            case "q": log("Developer: stop"); return .quit
            default: continue
            }
        }
    }

    public func onFailure(taskID id: String, reason: String, logPath: String, attempt: Int) throws -> Bool {
        switch waitDeveloper(title: "Task \(id) failed", message: "\(reason). Check \(logPath), fix the cause, then press Enter to retry.") {
        case .retry: return true
        case .skip:  return false
        case .quit:
            park(taskID: id, status: "failed", reason: reason, attempt: attempt)
            updateRunState(stage: "failed", task: id, attempt: attempt)
            try die("Stopped at task \(id) (\(reason)). Fix the cause, then run: \(runCmdPrefix) execute")
        }
    }

    public func runArbiterForQuestion(tag: String, qid: String, heading: String, taskRel: String) throws -> (mdURL: URL, verdict: String) {
        let logURL = runDir.appendingPathComponent("logs/arbiter-\(tag).log")
        let mdURL = arbiterDir.appendingPathComponent("\(tag).md")
        let taskNote = taskRel.isEmpty ? "" : " Active task: \(taskRel)."
        let briefNote = FileManager.default.fileExists(atPath: designBrief.path) ? " Phase design brief: planning/run/design-brief.md." : ""

        log("Spec Arbiter (\(qid), \(arbiterRunner)/\(arbiterModel)): checking \(heading)")
        let snap = try Arbiter.collectDisallowedState(allowGlobs: [], cwd: repoRoot)
        let ok = AgentRunner.runHeadless(
            role: "arbiter",
            runner: arbiterRunner,
            model: arbiterModel,
            logURL: logURL,
            prompt: "Act as the Spec Arbiter (\(automationDoc), Spec Arbiter). Evaluate ONLY this open blocking question in \(questionsRel): \"\(heading)\".\(taskNote)\(briefNote) Output your structured report directly as your final response.",
            tools: "Read,Grep,Glob",
            settingsFile: claudeAutoSettings,
            cwd: repoRoot,
            env: env
        )
        if ok {
            let after = try Arbiter.collectDisallowedState(allowGlobs: [], cwd: repoRoot)
            let bad = Set(snap.keys).union(after.keys).filter { snap[$0] != after[$0] }
            if !bad.isEmpty {
                try die("Spec Arbiter modified files unexpectedly. Inspect git status.")
            }
            _ = try Arbiter.extractResult(logPath: logURL, outPath: mdURL)
        } else {
            log("Spec Arbiter (\(qid)): \(arbiterRunner) exited with an error (see \(FileUtilities.relativePath(from: repoRoot, to: logURL))); falling back to human")
            let fallback = "VERDICT: needs-human\n\n## Question\n\(heading)\n\n## Context found\nSpec Arbiter could not run (see \(FileUtilities.relativePath(from: repoRoot, to: logURL))).\n"
            try fallback.write(to: mdURL, atomically: true, encoding: .utf8)
        }
        let reportText = (try? String(contentsOf: mdURL, encoding: .utf8)) ?? ""
        return (mdURL, Arbiter.parseReport(reportText).verdict)
    }

    public func applySpecOption(tag: String, qid: String, heading: String, arbiterMD: URL, optNum: Int) throws -> Bool {
        if arbiterRunner == "claude" && !FileManager.default.fileExists(atPath: claudeSpecSettings.path) {
            TTYIO.printTTY("error: missing \(claudeSpecSettings.path) — run: \(config.harnessRelDir)/bin/harness sync\n")
            return false
        }
        let reportText = try String(contentsOf: arbiterMD, encoding: .utf8)
        let report = Arbiter.parseReport(reportText)
        guard let chosen = report.options.first(where: { $0.number == optNum }) else { return false }

        var chosenText = ""
        for (h, b) in report.sections where !Arbiter.isOptionHeading(h) {
            chosenText += "## \(h)\n\(b)\n\n"
        }
        chosenText += "## Chosen Option \(chosen.number): \(chosen.title)\n\(chosen.body)\n"

        let chosenURL = arbiterDir.appendingPathComponent("\(tag)-opt-\(optNum).md")
        try chosenText.write(to: chosenURL, atomically: true, encoding: .utf8)
        let chosenRel = FileUtilities.relativePath(from: repoRoot, to: chosenURL)
        let logURL = runDir.appendingPathComponent("logs/spec-apply-\(tag)-opt-\(optNum).log")

        log("Spec Applier (\(qid), \(arbiterRunner)/\(arbiterModel)): applying option \(optNum)")
        let snap = try Arbiter.collectDisallowedState(allowGlobs: [], cwd: repoRoot)
        let ok = AgentRunner.runHeadless(
            role: "spec_applier",
            runner: arbiterRunner,
            model: arbiterModel,
            logURL: logURL,
            prompt: "Act as the Spec Applier (\(automationDoc), Spec Applier). Apply the exact developer-approved option in \(chosenRel) to the target file(s) it names (following \(config.harnessRelDir)/core/docs/DOC-FORMAT.md for docs/spec/) and remove the answered question \"\(heading)\" from \(questionsRel). Do not make any unrelated edits.",
            tools: "Read,Grep,Glob,Write,Edit",
            settingsFile: claudeSpecSettings,
            cwd: repoRoot,
            env: env
        )
        if !ok {
            log("Spec Applier (\(qid)): \(arbiterRunner) exited with an error (see \(FileUtilities.relativePath(from: repoRoot, to: logURL)))")
            return false
        }
        _ = try? Arbiter.removeQuestion(at: questionsURL, target: heading)
        _ = try? commitApprovedChanges(before: snap, message: "Update docs for \(qid) (option \(optNum))")
        log("Spec Applier (\(qid)): committed option \(optNum)")
        return true
    }

    public func resolveQuestionInteractive(tag: String, qid: String, heading: String, arbiterMD: URL) throws -> ResolveOutcome {
        notify(title: "Question \(qid)", message: "Needs design decision: \(heading)")
        if !TTYIO.hasTTY(environment: env) {
            log("No interactive terminal (/dev/tty); parking question \(qid) for: \(runCmdPrefix) answer")
            return .skip
        }

        let reportText = (try? String(contentsOf: arbiterMD, encoding: .utf8)) ?? ""
        let report = Arbiter.parseReport(reportText)
        let optCount = report.options.count

        var summary = "\nArbiter verdict: \(report.verdict)\n\(String(repeating: "-", count: 60))\n"
        for (h, b) in report.sections where !Arbiter.isOptionHeading(h) {
            summary += "## \(h)\n\(b)\n\n"
        }
        for opt in report.options {
            summary += "[\(opt.number)] \(opt.title)\n"
            for ln in opt.body.components(separatedBy: "\n") { summary += "    \(ln)\n" }
            summary += "\n"
        }
        TTYIO.printTTY(summary)

        while true {
            let promptStr: String
            if optCount > 0 {
                promptStr = "  [1..\(optCount)] apply option   [c] copy for Design Chat   [d] discuss inline (\(arbiterRunner))   [s] skip   [q] stop\n> "
            } else {
                promptStr = "  [c] copy for Design Chat   [d] discuss inline (\(arbiterRunner))   [s] skip   [q] stop\n> "
            }
            let ans = TTYIO.readLineTTY(prompt: promptStr) ?? "q"
            if let num = Int(ans), num >= 1 {
                if num <= optCount {
                    if try applySpecOption(tag: tag, qid: qid, heading: heading, arbiterMD: arbiterMD, optNum: num) {
                        return .applied
                    }
                    TTYIO.printTTY("Spec Applier failed (check planning/run/logs/). Choose another option.\n")
                } else {
                    TTYIO.printTTY("Enter a number between 1 and \(optCount).\n")
                }
                continue
            }

            switch ans.lowercased() {
            case "c":
                refreshMirror()
                let baseBranch = baseBranchName()
                let briefFile = arbiterDir.appendingPathComponent("\(tag)-chat-brief.md")
                let brief = Arbiter.buildChatBrief(
                    qPath: questionsURL,
                    arbiterPath: arbiterMD,
                    baseCommit: currentBaseCommit(),
                    includeWording: false,
                    cwd: repoRoot,
                    questionsRel: questionsRel,
                    runID: runID,
                    baseBranch: baseBranch
                )
                try (brief + "\n").write(to: briefFile, atomically: true, encoding: .utf8)
                if TTYIO.copyToClipboard(brief + "\n", environment: env) {
                    TTYIO.printTTY("\nCopied Design Chat brief to clipboard (also saved to \(FileUtilities.relativePath(from: repoRoot, to: briefFile))).\n")
                } else {
                    TTYIO.printTTY("\n--- Copy this into your Design Chat ---\n\(brief)\n---------------------------------------\n")
                }
                if !runID.isEmpty {
                    while true {
                        let waitAns = TTYIO.readLineTTY(prompt: "Update & commit docs/spec/ on '\(baseBranch)' (or resolve via MCP), then press Enter to sync into auto/\(runID) (or \"b\" to go back): ") ?? "b"
                        if waitAns.lowercased() == "b" { break }
                        // Check if already resolved via MCP (`harness_resolve_question`) while waiting.
                        let qTxt = (try? String(contentsOf: questionsURL, encoding: .utf8)) ?? ""
                        let stillHas = Arbiter.parseQuestions(qTxt).contains { $0.heading == heading || $0.qid == heading }
                        if !stillHas {
                            refreshMirror()
                            log("Developer resolved \(qid) via Design Chat / MCP")
                            return .manual
                        }
                        do {
                            let res = try DesignerBridge.resolveQuestionFromMain(
                                slug: runID,
                                questionTarget: heading,
                                syncSpecs: true,
                                allowNoSpecChange: false,
                                startDir: repoRoot
                            )
                            log("Synced \(res.syncedFiles.joined(separator: ", ")) from \(baseBranch) and resolved \(qid)")
                            return .manual
                        } catch DesignerBridgeError.noSpecChangesOnMain {
                            let confirm = TTYIO.readLineTTY(prompt: "No new committed docs/spec/ changes found on '\(baseBranch)'. Mark \(qid) resolved anyway? [y/N]: ") ?? "n"
                            if confirm.lowercased() == "y" {
                                _ = try DesignerBridge.resolveQuestionFromMain(
                                    slug: runID,
                                    questionTarget: heading,
                                    syncSpecs: false,
                                    allowNoSpecChange: true,
                                    startDir: repoRoot
                                )
                                log("Developer resolved \(qid) without spec diff")
                                return .manual
                            }
                        } catch let err as DesignerBridgeError {
                            TTYIO.printTTY("\(err)\n")
                        }
                    }
                } else {
                    while true {
                        let waitAns = TTYIO.readLineTTY(prompt: "Update docs/spec/ and remove the question in \(questionsRel), then press Enter (or \"b\" to go back): ") ?? "b"
                        if waitAns.lowercased() == "b" { break }
                        let qTxt = (try? String(contentsOf: questionsURL, encoding: .utf8)) ?? ""
                        let stillHas = Arbiter.parseQuestions(qTxt).contains { $0.heading == heading || $0.qid == heading }
                        if !stillHas {
                            try commitSpecChanges(message: "Update spec for \(qid) (design chat)")
                            log("Developer resolved \(qid) via Design Chat")
                            return .manual
                        }
                        TTYIO.printTTY("Question \"\(heading)\" is still in \(questionsRel). Remove it once answered, or press \"b\" to go back.\n")
                    }
                }

            case "d":
                let snap = try Arbiter.collectDisallowedState(allowGlobs: [], cwd: repoRoot)
                let mdRel = FileUtilities.relativePath(from: repoRoot, to: arbiterMD)
                _ = AgentRunner.runInteractive(
                    role: "discuss",
                    runner: arbiterRunner,
                    model: arbiterModel,
                    prompt: "Let's resolve this open question from \(questionsRel): \"\(heading)\". Read \(mdRel) first for the cross-spec analysis and options. Discuss with me, then once we agree, update the target file(s) we agree on (following \(config.harnessRelDir)/core/docs/DOC-FORMAT.md for docs/spec/) and remove the question from \(questionsRel).",
                    settingsFile: claudeSpecSettings,
                    harnessRelDir: config.harnessRelDir,
                    cwd: repoRoot,
                    env: env
                )
                let qTxt = (try? String(contentsOf: questionsURL, encoding: .utf8)) ?? ""
                let stillHas = Arbiter.parseQuestions(qTxt).contains { $0.heading == heading || $0.qid == heading }
                if !stillHas {
                    _ = try? commitApprovedChanges(before: snap, message: "Update docs for \(qid) (inline design)")
                    log("Developer resolved \(qid) via inline \(arbiterRunner) session")
                    return .manual
                }
                TTYIO.printTTY("Question \"\(heading)\" is still in \(questionsRel).\n")

            case "s":
                log("Developer: skip question \(qid)")
                return .skip

            case "q":
                log("Developer: stop at question \(qid)")
                return .quit

            default:
                continue
            }
        }
    }

    public func triageQuestions(ctxTag: String, beforeHeadings: Set<String>?, taskRel: String) throws -> (status: TriageStatus, resolvedFiles: [String]) {
        guard let qText = try? String(contentsOf: questionsURL, encoding: .utf8) else {
            return (.none, [])
        }
        let sections = Arbiter.parseQuestions(qText).filter { sec in
            guard sec.severity == "blocking" else { return false }
            if let before = beforeHeadings { return !before.contains(sec.heading) }
            return true
        }

        var anyResolved = false
        var anyAnswered = false
        var anySkipped = false
        var resolvedFiles: [String] = []
        var idx = 0

        for sec in sections {
            let curTxt = (try? String(contentsOf: questionsURL, encoding: .utf8)) ?? ""
            if !Arbiter.parseQuestions(curTxt).contains(where: { $0.heading == sec.heading }) {
                anyAnswered = true
                continue
            }
            idx += 1
            let cleanID = sec.qid.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
            let qTag = "\(ctxTag)-\(idx)-\(cleanID)"
            let (mdURL, verdict) = try runArbiterForQuestion(tag: qTag, qid: sec.qid, heading: sec.heading, taskRel: taskRel)
            let mdRel = FileUtilities.relativePath(from: repoRoot, to: mdURL)

            if verdict == "resolved" {
                log("Spec Arbiter resolved \(sec.qid) from existing spec (\(mdRel))")
                _ = try? Arbiter.removeQuestion(at: questionsURL, target: sec.heading)
                if taskRel.isEmpty {
                    try commitSpecChanges(message: "Resolve false-blocker question \(sec.qid) from existing spec")
                }
                anyResolved = true
                resolvedFiles.append(mdRel)
            } else {
                switch try resolveQuestionInteractive(tag: qTag, qid: sec.qid, heading: sec.heading, arbiterMD: mdURL) {
                case .applied, .manual: anyAnswered = true
                case .skip: anySkipped = true
                case .quit: return (.quit, resolvedFiles)
                }
            }
        }

        if anySkipped { return (.skipped, resolvedFiles) }
        if anyAnswered { return (.answered, resolvedFiles) }
        if anyResolved { return (.resolved, resolvedFiles) }
        return (.none, resolvedFiles)
    }

    public func blockingQuestionHeadings() -> Set<String> {
        guard let txt = try? String(contentsOf: questionsURL, encoding: .utf8) else { return [] }
        return Set(Arbiter.parseQuestions(txt).filter { $0.severity == "blocking" }.map(\.heading))
    }

    // MARK: - Single Task Execution Loop

    public func runTask(_ fileURL: URL) throws {
        let relFile = FileUtilities.relativePath(from: repoRoot, to: fileURL)
        let id = taskID(for: fileURL)
        let title = taskTitle(for: fileURL)
        let taskText = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        let isTester = taskText.components(separatedBy: "\n").contains { $0.hasPrefix("Role: Tester") }

        let agent = isTester ? "tester" : "executor"
        var runner = isTester ? testerRunner : executorRunner
        var model = isTester ? testerModel : executorModel
        var q = questionsSum()
        var w = wordingQuestionsCount()
        var feedback = ""
        var attempt = 0
        var arbiterResolutions = 0
        let qScopeNote = runID.isEmpty ? "" : " Log any open questions in \(questionsRel) (instead of planning/QUESTIONS.md)."

        log("Task \(id) (\(agent), \(runner)/\(model)): \(title)")

        while true {
            if attempt >= maxAttempts + 1 {
                let reason = "still failing after \(attempt) attempts"
                log("Task \(id): \(reason)")
                if try onFailure(taskID: id, reason: reason, logPath: "planning/run/logs/", attempt: attempt) {
                    attempt = 0
                    runner = isTester ? testerRunner : executorRunner
                    model = isTester ? testerModel : executorModel
                    continue
                }
                park(taskID: id, status: "failed", reason: reason, attempt: attempt)
                return
            }

            attempt += 1
            if attempt > maxAttempts {
                runner = escalationRunner
                model = escalationModel
            }
            setStatus(taskID: id, status: "running", attempt: attempt)
            updateRunState(stage: "executing", task: id, attempt: attempt)

            let beforeHeadings = blockingQuestionHeadings()
            let agentLog = runDir.appendingPathComponent("logs/\(id)-\(agent)-\(attempt).log")
            let ok = AgentRunner.runHeadless(
                role: agent,
                runner: runner,
                model: model,
                logURL: agentLog,
                prompt: "Run task \(relFile) in automated mode (\(automationDoc), Executor and Tester\(stackAutoNote)).\(qScopeNote)\(feedback)",
                tools: "",
                settingsFile: nil,
                cwd: repoRoot,
                env: env
            )
            if !ok {
                log("Task \(id) attempt \(attempt): \(runner) exited with an error")
                if try onFailure(taskID: id, reason: "\(runner) exited with an error (usage limit or crash)", logPath: FileUtilities.relativePath(from: repoRoot, to: agentLog), attempt: attempt) {
                    attempt -= 1
                    continue
                }
                park(taskID: id, status: "failed", reason: "\(runner) exited with an error", attempt: attempt)
                return
            }

            if questionsSum() != q {
                log("Task \(id) attempt \(attempt): blocking question added to \(questionsRel)")
                let (tStatus, resolvedFiles) = try triageQuestions(ctxTag: "task-\(id)-a\(attempt)", beforeHeadings: beforeHeadings, taskRel: relFile)
                switch tStatus {
                case .resolved:
                    q = questionsSum(); w = wordingQuestionsCount()
                    arbiterResolutions += 1
                    if arbiterResolutions <= 2 { attempt -= 1 }
                    feedback = " The Spec Arbiter answered your question from existing specs: read \(resolvedFiles.joined(separator: " ")), keep the work you already did, and finish the task."
                    continue
                case .answered:
                    q = questionsSum(); w = wordingQuestionsCount()
                    attempt -= 1
                    let extra = resolvedFiles.isEmpty ? "" : " Also read \(resolvedFiles.joined(separator: " "))."
                    feedback = " Your question was answered in the spec: re-read the updated rules in docs/spec/ that the task quotes,\(extra) keep the work you already did, and finish the task."
                    continue
                case .skipped:
                    park(taskID: id, status: "blocked", reason: "question added to \(questionsRel)", attempt: attempt)
                    return
                case .quit:
                    park(taskID: id, status: "blocked", reason: "question added to \(questionsRel)", attempt: attempt)
                    updateRunState(stage: "blocked", task: id, attempt: attempt)
                    try die("Stopped at task \(id) (question in \(questionsRel)). Run: \(runCmdPrefix) answer, then \(runCmdPrefix) execute")
                case .none:
                    break
                }
            }

            let wNow = wordingQuestionsCount()
            if wNow != w {
                log("Task \(id) attempt \(attempt): wording-only spec note added to \(questionsRel) (continuing)")
                w = wNow
            }

            let checkLog = runDir.appendingPathComponent("logs/\(id)-check-\(attempt).log")
            let checkLogRel = FileUtilities.relativePath(from: repoRoot, to: checkLog)
            var checkBuf = ""

            let (pathsOK, pathErr) = try verifyChangedPaths(role: agent, taskFileRel: relFile)
            if !pathsOK {
                checkBuf += pathErr
                try checkBuf.write(to: checkLog, atomically: true, encoding: .utf8)
                log("Task \(id) attempt \(attempt): forbidden path(s) modified")
                feedback = " Attempt \(attempt) modified forbidden path(s): read \(checkLogRel), revert those files, and keep edits within your role's allowed paths."
                continue
            }

            let updatedTaskText = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
            if !updatedTaskText.components(separatedBy: "\n").contains(where: { $0.hasPrefix("## Handover") }) {
                checkBuf += "error: Missing \"## Handover\" section in \(relFile) (AGENTS.md, Handover).\n"
                try checkBuf.write(to: checkLog, atomically: true, encoding: .utf8)
                log("Task \(id) attempt \(attempt): missing handover in \(relFile)")
                feedback = " Attempt \(attempt) did not append '## Handover' to \(relFile) (see \(checkLogRel)). Append the required handover section."
                continue
            }

            var buildOnly = false
            var checkCmdLabel = "scripts/check.sh"
            if let deferredID = deferredTesterID(fileURL) {
                let pendingNames = (try? FileManager.default.contentsOfDirectory(atPath: pendingDir.path)) ?? []
                if pendingNames.contains(where: { $0.hasPrefix("\(deferredID)-") && $0.hasSuffix(".md") }) {
                    buildOnly = true
                    checkCmdLabel = "scripts/check.sh --build-only"
                    log("Task \(id) attempt \(attempt): test execution deferred to tester task \(deferredID) (running build-only check)")
                }
            }

            let checkScript = repoRoot.appendingPathComponent("scripts/check.sh")
            let checkArgs = buildOnly ? ["--build-only"] : []
            let chkRes = try ProcessRunner.run(executable: checkScript.path, arguments: checkArgs, cwd: repoRoot, environment: env)
            checkBuf += chkRes.stdout + chkRes.stderr
            try checkBuf.write(to: checkLog, atomically: true, encoding: .utf8)
            if !chkRes.succeeded {
                log("Task \(id) attempt \(attempt): checks failed")
                feedback = " Attempt \(attempt) failed \(checkCmdLabel): read \(checkLogRel) and fix every error."
                continue
            }

            let uiScript = repoRoot.appendingPathComponent("scripts/ui-test.sh")
            if isUITestTask(fileURL) && FileManager.default.fileExists(atPath: uiScript.path) && PlatformUtils.isExecutable(uiScript) {
                refreshSlotEnv()
                let suite = uiTestSuite(fileURL)
                let uiArgs = suite.isEmpty ? [] : ["--only", suite]
                if !suite.isEmpty {
                    log("Task \(id) attempt \(attempt): running scripts/ui-test.sh --only \(suite)")
                } else {
                    log("Task \(id) attempt \(attempt): running scripts/ui-test.sh")
                }
                let uiRes = try ProcessRunner.run(executable: uiScript.path, arguments: uiArgs, cwd: repoRoot, environment: env)
                checkBuf += uiRes.stdout + uiRes.stderr
                try checkBuf.write(to: checkLog, atomically: true, encoding: .utf8)
                if !uiRes.succeeded {
                    if !suite.isEmpty {
                        log("Task \(id) attempt \(attempt): UI tests (\(suite)) failed")
                        feedback = " Attempt \(attempt) failed scripts/ui-test.sh --only \(suite): read \(checkLogRel) and fix every error."
                    } else {
                        log("Task \(id) attempt \(attempt): UI tests failed")
                        feedback = " Attempt \(attempt) failed scripts/ui-test.sh: read \(checkLogRel) and fix every error."
                    }
                    continue
                }
            }

            log("Task \(id) attempt \(attempt): checks passed")
            try commitTask(fileURL: fileURL, id: id, title: title, attempt: attempt)
            return
        }
    }
}
