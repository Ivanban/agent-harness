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
        let color = TerminalStyle.stdoutColorEnabled(environment: env)
        let okTag = TerminalStyle.green("ok:", enabled: color)
        let warnTag = TerminalStyle.yellow("warning:", bold: true, enabled: color)
        let failTag = TerminalStyle.red("FAILED:", bold: true, enabled: color)

        print(TerminalStyle.formatSectionHeader("Harness sync", color: color))
        let syncRC = try SyncEngine.sync(projectRoot: projectRoot, harnessDir: harnessDir, checkOnly: true, environment: env)
        if syncRC != 0 { status = 1 }
        _ = UpdateManager.check(projectRoot: projectRoot)

        let cfg = try HarnessConfig.loadMerged(projectRoot: projectRoot, harnessDir: harnessDir, environment: env)
        let budget = cfg.tokenBudget

        print(TerminalStyle.formatSectionHeader("Context size", color: color))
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
            print("\(warnTag) \(label) is about \(tokens) tokens (budget \(budget)). Move content to docs/ or a skill.")
        } else {
            print("\(okTag) \(label) is about \(tokens) of \(budget) tokens")
        }

        print(TerminalStyle.formatSectionHeader("Build", color: color))
        let buildScript = projectRoot.appendingPathComponent("scripts/build.sh")
        let buildCode = (try? ProcessRunner.runPassthrough(executable: buildScript.path, cwd: projectRoot, environment: env)) ?? 1
        if buildCode == 0 {
            print("\(okTag) build")
        } else {
            print("\(failTag) build")
            status = 1
        }

        let testScript = projectRoot.appendingPathComponent("scripts/test.sh")
        if buildOnly {
            print(TerminalStyle.formatSectionHeader("Tests (build-only)", color: color))
            let testCode = (try? ProcessRunner.runPassthrough(executable: testScript.path, arguments: ["--build-only"], cwd: projectRoot, environment: env)) ?? 1
            if testCode == 0 { print("\(okTag) tests compiled") } else { print("\(failTag) test build"); status = 1 }
        } else {
            print(TerminalStyle.formatSectionHeader("Tests", color: color))
            let testCode = (try? ProcessRunner.runPassthrough(executable: testScript.path, cwd: projectRoot, environment: env)) ?? 1
            if testCode == 0 { print("\(okTag) tests") } else { print("\(failTag) tests"); status = 1 }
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
        if RunsManager.isTreeDirty(repoDir: projectRoot) {
            print("Working tree not clean. Commit or stash first.")
            return 1
        }

        let runDir = projectRoot.appendingPathComponent("planning/run")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: runDir.path, isDirectory: &isDir), isDir.boolValue else {
            print("Nothing to clean.")
            return 0
        }

        // Name archive after most recently modified base-<branch> file (ignoring `.review*` sidecars).
        let items = (try? fm.contentsOfDirectory(at: runDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let baseFiles = items.filter {
            let n = $0.lastPathComponent
            return n.hasPrefix("base-") && !n.contains(".review")
        }.sorted { a, b in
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
        let prunedArchives = PlanningCleanup.pruneArchives(mainRoot: projectRoot)
        if !prunedArchives.isEmpty {
            print("Pruned \(prunedArchives.count) old archive(s) in planning/run/archive/ (keeping last \(PlanningCleanup.defaultArchiveRetention)).")
        }
        print("Deleted the run logs and state.")
        if let (mainRoot, commonDir) = try? RunsManager.getRepoTopology(startDir: projectRoot),
           let preview = try? PlanningCleanup.pruneHistoricalPlanning(mainRoot: mainRoot, commonDir: commonDir, dryRun: true),
           !preview.removedPlanningFiles.isEmpty {
            print("Tip: \(preview.removedPlanningFiles.count) merged planning file(s) remain in planning/. Run: scripts/run-plan.sh prune")
        }
        return 0
    }

    /// Formats one line of an agent log (stream-json or plain text) — replaces jq in follow-log.sh.
    public static func formatLogLine(
        _ line: String,
        color: Bool = false,
        verbose: Bool = false
    ) -> [String] {
        guard let data = line.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [TerminalStyle.formatPlainLogLine(line, color: color)]
        }

        let type = obj["type"] as? String

        if type == "system", (obj["subtype"] as? String) == "init" {
            let model = (obj["model"] as? String) ?? ""
            let msg = model.isEmpty ? "● session started" : "● session started (\(model))"
            return [TerminalStyle.gray(msg, enabled: color)]
        }

        if type == "assistant",
           let msg = obj["message"] as? [String: Any],
           let content = msg["content"] as? [[String: Any]] {
            var out: [String] = []
            for item in content {
                let kind = item["type"] as? String
                if kind == "tool_use" {
                    let name = (item["name"] as? String) ?? ""
                    let input = (item["input"] as? [String: Any]) ?? [:]
                    out.append(formatToolUse(name: name, input: input, color: color, verbose: verbose))
                } else if kind == "text", let text = item["text"] as? String {
                    out.append(contentsOf: formatAssistantText(text, color: color, verbose: verbose))
                }
            }
            return out
        }

        if type == "user",
           let msg = obj["message"] as? [String: Any],
           let content = msg["content"] as? [[String: Any]] {
            var out: [String] = []
            for item in content where (item["type"] as? String) == "tool_result" && ((item["is_error"] as? Bool) == true) {
                let snippet = extractToolResultSnippet(item["content"], verbose: verbose)
                if !snippet.isEmpty {
                    let prefix = TerminalStyle.red("✗ tool error:", bold: true, enabled: color)
                    out.append("\(prefix) \(TerminalStyle.red(snippet, enabled: color))")
                }
            }
            return out
        }

        // Top-level stream-json tool events (Gemini / Agy runners)
        if type == "tool_use" {
            let name = (obj["tool_name"] as? String) ?? (obj["name"] as? String) ?? ""
            let input = (obj["parameters"] as? [String: Any]) ?? (obj["input"] as? [String: Any]) ?? [:]
            return [formatToolUse(name: name, input: input, color: color, verbose: verbose)]
        }
        if type == "tool_result" {
            let isErr = (obj["is_error"] as? Bool) == true || ((obj["status"] as? String)?.lowercased() == "error")
            if isErr {
                let snippet = extractToolResultSnippet(obj["output"] ?? obj["error"] ?? obj["content"], verbose: verbose)
                if !snippet.isEmpty {
                    let prefix = TerminalStyle.red("✗ tool error:", bold: true, enabled: color)
                    return ["\(prefix) \(TerminalStyle.red(snippet, enabled: color))"]
                }
            }
            return []
        }

        if type == "message", (obj["role"] as? String) == "assistant" {
            let content = obj["content"].map { "\($0)" } ?? ""
            return formatAssistantText(content, color: color, verbose: verbose)
        }

        if type == "result" {
            let subtype = (obj["subtype"] as? String) ?? ""
            let rawBody = (obj["result"] ?? obj["response"]).map { "\($0)" } ?? ""
            let limit = verbose ? Int.max : 300
            let body = rawBody.count > limit ? String(rawBody.prefix(limit)) + "…" : rawBody
            let isErr = (obj["is_error"] as? Bool) == true || subtype.lowercased().contains("error")

            var metaParts: [String] = []
            if let ms = obj["duration_ms"] as? Double, ms > 0 {
                metaParts.append(String(format: "%.1fs", ms / 1000.0))
            } else if let ms = obj["duration_ms"] as? Int, ms > 0 {
                metaParts.append(String(format: "%.1fs", Double(ms) / 1000.0))
            }
            if let cost = obj["total_cost_usd"] as? Double, cost > 0 {
                metaParts.append(String(format: "$%.2f", cost))
            }
            let metaSuffix = metaParts.isEmpty ? "" : " " + TerminalStyle.gray("[\(metaParts.joined(separator: " · "))]", enabled: color)

            if !color {
                return ["DONE (\(subtype)): \(body)\(metaSuffix)"]
            }
            let badge = isErr
                ? TerminalStyle.red("✗ DONE (\(subtype)):", bold: true, enabled: true)
                : TerminalStyle.green("✓ DONE (\(subtype)):", bold: true, enabled: true)
            return ["\(badge) \(body)\(metaSuffix)"]
        }

        return []
    }

    private static func formatToolUse(
        name: String,
        input: [String: Any],
        color: Bool,
        verbose: Bool
    ) -> String {
        var detail = ""
        if let fp = input["file_path"] as? String, !fp.isEmpty {
            detail = fp
        } else if let pat = input["pattern"] as? String, !pat.isEmpty {
            if let path = input["path"] as? String, !path.isEmpty {
                detail = "\(pat) (\(path))"
            } else {
                detail = pat
            }
        } else if let path = input["path"] as? String, !path.isEmpty {
            detail = path
        } else if let cmd = input["command"] as? String, !cmd.isEmpty {
            let flat = cmd.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ")
            detail = (!verbose && flat.count > 140) ? String(flat.prefix(140)) + "…" : flat
        } else if let query = (input["query"] as? String) ?? (input["url"] as? String) ?? (input["description"] as? String), !query.isEmpty {
            detail = (!verbose && query.count > 140) ? String(query.prefix(140)) + "…" : query
        }

        guard color else {
            return detail.isEmpty ? "→ \(name)" : "→ \(name) \(detail)"
        }

        let lower = name.lowercased()
        let styledName: String
        if lower.contains("edit") || lower.contains("write") || lower.contains("replace") || lower.contains("patch") {
            styledName = TerminalStyle.yellow(name, bold: true, enabled: true)
        } else if lower.contains("bash") || lower.contains("shell") || lower.contains("command") || lower.contains("exec") {
            styledName = TerminalStyle.magenta(name, bold: true, enabled: true)
        } else if lower.contains("read") || lower.contains("view") || lower.contains("glob") || lower.contains("grep") || lower.contains("find") || lower.contains("list") || lower == "ls" {
            styledName = TerminalStyle.cyan(name, bold: true, enabled: true)
        } else {
            styledName = TerminalStyle.blue(name, bold: true, enabled: true)
        }

        let arrow = TerminalStyle.gray("→", enabled: true)
        if detail.isEmpty {
            return "\(arrow) \(styledName)"
        }
        return "\(arrow) \(styledName) \(TerminalStyle.dim(detail, enabled: true))"
    }

    private static func formatAssistantText(_ text: String, color: Bool, verbose: Bool) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let prefix = color ? "  \(TerminalStyle.gray("│", enabled: true)) " : "  "
        let rawLines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        if verbose {
            return rawLines.map { "\(prefix)\($0)" }
        }

        let maxLines = 4
        let maxLineLen = 220
        var out: [String] = []
        for (i, ln) in rawLines.prefix(maxLines).enumerated() {
            var lineText = ln.count > maxLineLen ? String(ln.prefix(maxLineLen)) + "…" : ln
            if i == maxLines - 1 && rawLines.count > maxLines {
                lineText += color
                    ? " " + TerminalStyle.gray("(+\(rawLines.count - maxLines) more lines; pass --verbose to expand)", enabled: true)
                    : " (+\(rawLines.count - maxLines) more lines)"
            }
            out.append("\(prefix)\(lineText)")
        }
        return out
    }

    private static func extractToolResultSnippet(_ raw: Any?, verbose: Bool) -> String {
        var text = ""
        if let s = raw as? String {
            text = s
        } else if let arr = raw as? [[String: Any]] {
            text = arr.compactMap { $0["text"] as? String }.joined(separator: " ")
        } else if let raw {
            text = "\(raw)"
        }
        let flat = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = verbose ? Int.max : 220
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    /// Returns the most recently modified `.log` file inside `directory`, or `nil` if none exist.
    public static func latestLogFile(in directory: URL) -> URL? {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let candidates: [(url: URL, mtime: Date)] = items.compactMap { url in
            guard url.pathExtension == "log" else { return nil }
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
            guard vals?.isRegularFile == true else { return nil }
            return (url, vals?.contentModificationDate ?? .distantPast)
        }

        return candidates.max { a, b in
            if a.mtime != b.mtime { return a.mtime < b.mtime }
            return a.url.lastPathComponent < b.url.lastPathComponent
        }?.url
    }

    /// Follows a single log file live (like `tail -n +1 -f`) with zero `jq` dependency.
    public static func followLog(
        logURL: URL,
        once: Bool = false,
        color: Bool? = nil,
        verbose: Bool = false
    ) throws -> Int32 {
        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            PlatformUtils.writeStderr("error: log file not found: \(logURL.path)\n")
            return 1
        }
        let useColor = color ?? TerminalStyle.stdoutColorEnabled()
        let handle = try FileHandle(forReadingFrom: logURL)
        defer { try? handle.close() }

        var buffer = Data()
        var offset: UInt64 = 0

        func drainAvailable() {
            if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
               let size = (attrs[.size] as? NSNumber)?.uint64Value,
               size < offset {
                try? handle.seek(toOffset: 0)
                offset = 0
                buffer.removeAll(keepingCapacity: true)
            }
            let chunk = handle.availableData
            if !chunk.isEmpty {
                offset += UInt64(chunk.count)
                buffer.append(chunk)
                while let nlIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<nlIndex]
                    buffer = Data(buffer[buffer.index(after: nlIndex)...])
                    let line = String(decoding: lineData, as: UTF8.self)
                    for formatted in formatLogLine(line, color: useColor, verbose: verbose) {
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
                    for formatted in formatLogLine(line, color: useColor, verbose: verbose) {
                        print(formatted)
                    }
                    PlatformUtils.flushStdout()
                }
                return 0
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    /// Watches a logs directory (default `planning/run/logs/`) and automatically follows
    /// the newest active `.log` file, switching seamlessly as each phase or task starts.
    public static func followLatestLog(
        logsDir: URL,
        displayRoot: URL? = nil,
        once: Bool = false,
        color: Bool? = nil,
        verbose: Bool = false
    ) throws -> Int32 {
        let fm = FileManager.default
        let useColor = color ?? TerminalStyle.stdoutColorEnabled()

        func displayLabel(for url: URL) -> String {
            if let displayRoot {
                return FileUtilities.relativePath(from: displayRoot, to: url)
            }
            return url.lastPathComponent
        }

        if once {
            guard let latest = latestLogFile(in: logsDir) else {
                PlatformUtils.writeStderr("error: no .log files found in \(logsDir.path)\n")
                return 1
            }
            print(TerminalStyle.formatLogBanner(label: "Log: \(displayLabel(for: latest))", color: useColor))
            PlatformUtils.flushStdout()
            return try followLog(logURL: latest, once: true, color: useColor, verbose: verbose)
        }

        var currentURL: URL?
        var currentHandle: FileHandle?
        var currentOffset: UInt64 = 0
        var buffer = Data()
        var announcedWaiting = false
        var ticksSinceScan = 0

        defer { try? currentHandle?.close() }

        func flushLines(from handle: FileHandle, url: URL) {
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = (attrs[.size] as? NSNumber)?.uint64Value,
               size < currentOffset {
                try? handle.seek(toOffset: 0)
                currentOffset = 0
                buffer.removeAll(keepingCapacity: true)
            }
            let chunk = handle.availableData
            if !chunk.isEmpty {
                currentOffset += UInt64(chunk.count)
                buffer.append(chunk)
                while let nlIndex = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<nlIndex]
                    buffer = Data(buffer[buffer.index(after: nlIndex)...])
                    let line = String(decoding: lineData, as: UTF8.self)
                    for formatted in formatLogLine(line, color: useColor, verbose: verbose) {
                        print(formatted)
                        PlatformUtils.flushStdout()
                    }
                }
            }
        }

        while true {
            if currentURL == nil || ticksSinceScan >= 3 {
                ticksSinceScan = 0
                if let latest = latestLogFile(in: logsDir) {
                    if latest.standardizedFileURL.path != currentURL?.standardizedFileURL.path {
                        // Drain remaining output from previous file before switching.
                        if let prevHandle = currentHandle, let prevURL = currentURL {
                            flushLines(from: prevHandle, url: prevURL)
                            if !buffer.isEmpty {
                                let tail = String(decoding: buffer, as: UTF8.self)
                                for formatted in formatLogLine(tail, color: useColor, verbose: verbose) {
                                    print(formatted)
                                }
                                PlatformUtils.flushStdout()
                            }
                            try? prevHandle.close()
                        }
                        buffer.removeAll(keepingCapacity: true)
                        currentOffset = 0
                        if let nextHandle = try? FileHandle(forReadingFrom: latest) {
                            currentURL = latest
                            currentHandle = nextHandle
                            announcedWaiting = false
                            print(TerminalStyle.formatLogBanner(label: "Following: \(displayLabel(for: latest))", color: useColor))
                            PlatformUtils.flushStdout()
                        }
                    }
                } else if !announcedWaiting {
                    let dirLabel = displayRoot.map { FileUtilities.relativePath(from: $0, to: logsDir) } ?? logsDir.path
                    print(TerminalStyle.gray("Waiting for logs in \(dirLabel)/ (Ctrl+C to stop)...", enabled: useColor))
                    PlatformUtils.flushStdout()
                    announcedWaiting = true
                }
            }

            if let handle = currentHandle, let url = currentURL {
                flushLines(from: handle, url: url)
            }

            ticksSinceScan += 1
            Thread.sleep(forTimeInterval: 0.15)
        }
    }
}
