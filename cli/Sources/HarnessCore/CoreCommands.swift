import Foundation

public enum CoreCommands {
    /// Replaces core/scripts/check.sh.
    public static func check(
        projectRoot: URL,
        harnessDir: URL,
        buildOnly: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Int32 {
        var status: Int32 = 0
        var env = environment
        env["HARNESS_PROJECT_ROOT"] = projectRoot.path

        print("== Harness sync")
        let syncRC = try SyncEngine.sync(projectRoot: projectRoot, harnessDir: harnessDir, checkOnly: true, environment: env)
        if syncRC != 0 { status = 1 }
        _ = UpdateManager.check(projectRoot: projectRoot)

        let cfg = try HarnessConfig.loadMerged(projectRoot: projectRoot, harnessDir: harnessDir, environment: env)
        let budget = cfg.tokenBudget

        print("== Context size")
        let baseFiles = ["AGENTS.md", "CLAUDE.md"]
        let extraRules = (cfg.stackRules + cfg.projectRules).filter {
            FileManager.default.fileExists(atPath: projectRoot.appendingPathComponent($0).path)
        }
        let allContextFiles = baseFiles + extraRules
        var totalChars = 0
        for rel in allContextFiles {
            if let data = try? Data(contentsOf: projectRoot.appendingPathComponent(rel)) {
                totalChars += data.count
            }
        }
        let tokens = totalChars / 4
        let label = allContextFiles.joined(separator: " ")
        if tokens > budget {
            print("warning: \(label) is about \(tokens) tokens (budget \(budget)). Move content to docs/ or a skill.")
        } else {
            print("ok: \(label) is about \(tokens) of \(budget) tokens")
        }

        print("== Build")
        let buildScript = projectRoot.appendingPathComponent("scripts/build.sh")
        let buildCode = (try? ProcessRunner.runPassthrough(executable: buildScript.path, cwd: projectRoot, environment: env)) ?? 1
        if buildCode == 0 {
            print("ok: build")
        } else {
            print("FAILED: build")
            status = 1
        }

        let testScript = projectRoot.appendingPathComponent("scripts/test.sh")
        if buildOnly {
            print("== Tests (build-only)")
            let testCode = (try? ProcessRunner.runPassthrough(executable: testScript.path, arguments: ["--build-only"], cwd: projectRoot, environment: env)) ?? 1
            if testCode == 0 { print("ok: tests compiled") } else { print("FAILED: test build"); status = 1 }
        } else {
            print("== Tests")
            let testCode = (try? ProcessRunner.runPassthrough(executable: testScript.path, cwd: projectRoot, environment: env)) ?? 1
            if testCode == 0 { print("ok: tests") } else { print("FAILED: tests"); status = 1 }
        }

        return status
    }

    /// Replaces core/scripts/clean-run.sh.
    public static func cleanRun(projectRoot: URL) throws -> Int32 {
        let fm = FileManager.default
        let branch = try ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: projectRoot, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if branch.hasPrefix("auto/") {
            print("You are on \(branch): merge it and switch to main first.")
            return 1
        }
        let porcelain = try ProcessRunner.git(["status", "--porcelain"], cwd: projectRoot, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !porcelain.isEmpty {
            print("Working tree not clean. Commit or stash first.")
            return 1
        }

        let runDir = projectRoot.appendingPathComponent("planning/run")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: runDir.path, isDirectory: &isDir), isDir.boolValue else {
            print("Nothing to clean.")
            return 0
        }

        // Name archive after most recently modified base-* file, if any.
        let items = (try? fm.contentsOfDirectory(at: runDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let baseFiles = items.filter { $0.lastPathComponent.hasPrefix("base-") }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmm"
        var name = df.string(from: Date())
        if let latest = baseFiles.first {
            let suffix = String(latest.lastPathComponent.dropFirst("base-".count))
            name += "-\(suffix)"
        }

        let archive = runDir.appendingPathComponent("archive/\(name)")
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)

        let runLog = runDir.appendingPathComponent("run.log")
        if fm.fileExists(atPath: runLog.path) {
            try fm.moveItem(at: runLog, to: archive.appendingPathComponent("run.log"))
            print("Archived run.log to planning/run/archive/\(name)")
        } else {
            try? fm.removeItem(at: archive)
            print("Nothing to archive.")
        }

        for sub in ["logs", "verdicts", "arbiter"] {
            try? fm.removeItem(at: runDir.appendingPathComponent(sub))
        }
        for item in items {
            let n = item.lastPathComponent
            if n.hasPrefix("base-") || n == "review-round" || n == "qa-round" || n == "status.tsv"
                || n == "design-brief.md" || n.hasSuffix(".png") {
                try? fm.removeItem(at: item)
            }
        }
        print("Deleted the run logs and state.")
        return 0
    }

    /// Formats one line of an agent log (stream-json or plain text) — replaces jq in follow-log.sh.
    public static func formatLogLine(_ line: String) -> [String] {
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [line]
        }

        let type = obj["type"] as? String
        if type == "assistant",
           let msg = obj["message"] as? [String: Any],
           let content = msg["content"] as? [[String: Any]] {
            var out: [String] = []
            for item in content {
                let kind = item["type"] as? String
                if kind == "tool_use" {
                    let name = (item["name"] as? String) ?? ""
                    let input = (item["input"] as? [String: Any]) ?? [:]
                    let detail = (input["file_path"] as? String)
                        ?? (input["path"] as? String)
                        ?? (input["pattern"] as? String)
                        ?? (input["command"] as? String)
                        ?? ""
                    out.append("→ \(name) \(detail)")
                } else if kind == "text", let text = item["text"] as? String {
                    let flat = text.replacingOccurrences(of: "\n", with: " ")
                    out.append("  \(flat.prefix(200))")
                }
            }
            return out
        }
        if type == "message", (obj["role"] as? String) == "assistant" {
            let content = obj["content"].map { "\($0)" } ?? ""
            let flat = content.replacingOccurrences(of: "\n", with: " ")
            return ["  \(flat.prefix(200))"]
        }
        if type == "result" {
            let subtype = (obj["subtype"] as? String) ?? ""
            let body = (obj["result"] ?? obj["response"]).map { "\($0)" } ?? ""
            return ["DONE (\(subtype)): \(body.prefix(300))"]
        }
        return []
    }

    /// Follows a log file live (like `tail -n +1 -f`) with zero `jq` dependency.
    public static func followLog(logURL: URL, once: Bool = false) throws -> Int32 {
        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            PlatformUtils.writeStderr("error: log file not found: \(logURL.path)\n")
            return 1
        }
        let handle = try FileHandle(forReadingFrom: logURL)
        defer { try? handle.close() }

        var buffer = Data()
        func drainAvailable() {
            let chunk = handle.availableData
            if !chunk.isEmpty {
                buffer.append(chunk)
                while let nlIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<nlIndex]
                    buffer = Data(buffer[buffer.index(after: nlIndex)...])
                    let line = String(decoding: lineData, as: UTF8.self)
                    for formatted in formatLogLine(line) {
                        print(formatted)
                        PlatformUtils.flushStdout()
                    }
                }
            }
        }

        while true {
            drainAvailable()
            if once {
                if !buffer.isEmpty {
                    let line = String(decoding: buffer, as: UTF8.self)
                    for formatted in formatLogLine(line) { print(formatted) }
                }
                return 0
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }
}
