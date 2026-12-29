import Foundation

public enum Arbiter {
    public struct QuestionSection: Equatable, Sendable {
        public let qid: String
        public let heading: String
        public let severity: String // "blocking" | "wording"
        public let startLine: Int   // 0-based inclusive
        public let endLine: Int     // 0-based exclusive
        public let body: String
    }

    public struct Option: Equatable, Sendable {
        public let number: Int
        public let title: String
        public let body: String
    }

    public struct Report: Sendable {
        public let verdict: String
        public let sections: [(heading: String, body: String)]
        public let options: [Option]
    }

    private static let fenceRegex = try! NSRegularExpression(pattern: #"^\s*(```|~~~)"#)
    private static let h2Regex = try! NSRegularExpression(pattern: #"^##\s+(.*?)\s*$"#)
    private static let severityWordingRegex = try! NSRegularExpression(pattern: #"severity:[*\s]*wording\b"#, options: .caseInsensitive)
    private static let qidRegex = try! NSRegularExpression(pattern: #"^(Q[A-Za-z0-9_-]+)\b"#)
    private static let verdictRegex = try! NSRegularExpression(pattern: #"^VERDICT:\s*(resolved|needs-human)\s*$"#, options: .caseInsensitive)
    private static let optionRegex = try! NSRegularExpression(pattern: #"^Option\s+(\d+)\b(?:\s*[:—-]\s*(.*))?$"#, options: .caseInsensitive)

    private static func firstMatch(_ regex: NSRegularExpression, in s: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
    }

    private static func splitLinesPreservingEndings(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            if let nl = text[start...].firstIndex(of: "\n") {
                let next = text.index(after: nl)
                lines.append(String(text[start..<next]))
                start = next
            } else {
                lines.append(String(text[start..<text.endIndex]))
                break
            }
        }
        return lines
    }

    public static func parseQuestions(_ text: String) -> [QuestionSection] {
        let lines = splitLinesPreservingEndings(text)
        var sections: [(heading: String, start: Int)] = []
        var inFence = false
        var fenceMarker = ""

        for (idx, line) in lines.enumerated() {
            if let fm = firstMatch(fenceRegex, in: line), let r = Range(fm.range(at: 1), in: line) {
                let marker = String(line[r])
                if !inFence {
                    inFence = true
                    fenceMarker = marker
                } else if marker == fenceMarker {
                    inFence = false
                    fenceMarker = ""
                }
                continue
            }
            if inFence { continue }
            let trimmed = line.trimmingCharacters(in: .newlines)
            if let hm = firstMatch(h2Regex, in: trimmed), let r = Range(hm.range(at: 1), in: trimmed) {
                sections.append((String(trimmed[r]).trimmingCharacters(in: .whitespaces), idx))
            }
        }

        var out: [QuestionSection] = []
        for (i, sec) in sections.enumerated() {
            let end = (i + 1 < sections.count) ? sections[i + 1].start : lines.count
            let body = lines[sec.start..<end].joined()
            var sev = "blocking"
            var inF = false
            var fmCur = ""
            if sec.start + 1 < end {
                for ln in lines[(sec.start + 1)..<end] {
                    if let fm = firstMatch(fenceRegex, in: ln), let r = Range(fm.range(at: 1), in: ln) {
                        let marker = String(ln[r])
                        if !inF {
                            inF = true
                            fmCur = marker
                        } else if marker == fmCur {
                            inF = false
                            fmCur = ""
                        }
                        continue
                    }
                    if !inF && firstMatch(severityWordingRegex, in: ln) != nil {
                        sev = "wording"
                        break
                    }
                }
            }
            let qid: String
            if let m = firstMatch(qidRegex, in: sec.heading), let r = Range(m.range(at: 1), in: sec.heading) {
                qid = String(sec.heading[r])
            } else {
                qid = "Q\(i + 1)"
            }
            out.append(QuestionSection(
                qid: qid,
                heading: sec.heading,
                severity: sev,
                startLine: sec.start,
                endLine: end,
                body: body
            ))
        }
        return out
    }

    public static func parseMarkdownH2(_ text: String) -> [(heading: String, body: String)] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [(heading: String, start: Int)] = []
        var inFence = false
        var fenceMarker = ""

        for (idx, line) in lines.enumerated() {
            if let fm = firstMatch(fenceRegex, in: line), let r = Range(fm.range(at: 1), in: line) {
                let marker = String(line[r])
                if !inFence {
                    inFence = true
                    fenceMarker = marker
                } else if marker == fenceMarker {
                    inFence = false
                    fenceMarker = ""
                }
                continue
            }
            if inFence { continue }
            if let hm = firstMatch(h2Regex, in: line), let r = Range(hm.range(at: 1), in: line) {
                blocks.append((String(line[r]).trimmingCharacters(in: .whitespaces), idx))
            }
        }

        var out: [(String, String)] = []
        for (i, blk) in blocks.enumerated() {
            let end = (i + 1 < blocks.count) ? blocks[i + 1].start : lines.count
            let body = ((blk.start + 1) < end)
                ? lines[(blk.start + 1)..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            out.append((blk.heading, body))
        }
        return out
    }

    public static func parseReport(_ text: String) -> Report {
        var rawVerdict = "needs-human"
        for line in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.isEmpty { continue }
            if let m = firstMatch(verdictRegex, in: s), let r = Range(m.range(at: 1), in: s) {
                rawVerdict = String(s[r]).lowercased()
            }
            break
        }

        let sections = parseMarkdownH2(text)
        var options: [Option] = []
        for (heading, body) in sections {
            if let om = firstMatch(optionRegex, in: heading),
               let rNum = Range(om.range(at: 1), in: heading),
               let num = Int(heading[rNum]) {
                let title: String
                if om.range(at: 2).location != NSNotFound, let rTitle = Range(om.range(at: 2), in: heading) {
                    let t = String(heading[rTitle]).trimmingCharacters(in: .whitespaces)
                    title = t.isEmpty ? heading : t
                } else {
                    title = heading
                }
                options.append(Option(number: num, title: title, body: body))
            }
        }
        options.sort { $0.number < $1.number }

        if rawVerdict == "resolved" {
            let evidenceHeaders: Set<String> = ["answer", "citation", "citations", "rule", "rules"]
            let hasEvidence = sections.contains {
                evidenceHeaders.contains($0.heading.lowercased()) && !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if !hasEvidence {
                rawVerdict = "needs-human"
            }
        }

        return Report(verdict: rawVerdict, sections: sections, options: options)
    }

    public static func extractResult(logPath: URL, outPath: URL) throws -> Int32 {
        guard FileManager.default.fileExists(atPath: logPath.path) else {
            PlatformUtils.writeStderr("error: log file not found: \(logPath.path)\n")
            return 1
        }
        let rawText = (try? String(contentsOf: logPath, encoding: .utf8)) ?? ""
        var resultText = ""
        var lastAssistantParts: [String] = []
        var sawJSON = false

        for raw in rawText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                continue
            }
            sawJSON = true
            let type = obj["type"] as? String
            if type == "result" {
                for key in ["result", "response", "text", "content"] {
                    if let val = obj[key] as? String, !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        resultText = val.trimmingCharacters(in: .whitespacesAndNewlines)
                        break
                    }
                }
            } else if type == "assistant" {
                let msg = (obj["message"] as? [String: Any]) ?? [:]
                var parts: [String] = []
                if let str = msg["content"] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parts.append(str)
                } else if let list = msg["content"] as? [[String: Any]] {
                    for item in list where (item["type"] as? String) == "text" {
                        if let txt = item["text"] as? String, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            parts.append(txt)
                        }
                    }
                }
                if !parts.isEmpty {
                    lastAssistantParts = parts
                }
            } else if type == "message" && (obj["role"] as? String) == "assistant" {
                if let str = obj["content"] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lastAssistantParts.append(str)
                }
            } else if let resp = obj["response"] as? String, !resp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resultText = resp.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        var finalText = !resultText.isEmpty
            ? resultText
            : lastAssistantParts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)

        let lines = rawText.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if finalText.isEmpty && (!sawJSON || lines.contains { firstMatch(verdictRegex, in: $0.trimmingCharacters(in: .whitespaces)) != nil }) {
            var verdictIdx: Int?
            for (idx, ln) in lines.enumerated() {
                if firstMatch(verdictRegex, in: ln.trimmingCharacters(in: .whitespaces)) != nil {
                    verdictIdx = idx
                }
            }
            if let verdictIdx {
                finalText = lines[verdictIdx...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            } else if !sawJSON {
                finalText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        if finalText.isEmpty {
            finalText = "VERDICT: needs-human\n\n## Summary\nArbiter produced no parseable output."
        }

        try FileManager.default.createDirectory(at: outPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (finalText + "\n").write(to: outPath, atomically: true, encoding: .utf8)
        return 0
    }

    public static func removeQuestion(at qPath: URL, target: String) throws -> Bool {
        guard FileManager.default.fileExists(atPath: qPath.path) else { return false }
        let text = try String(contentsOf: qPath, encoding: .utf8)
        let lines = splitLinesPreservingEndings(text)
        let sections = parseQuestions(text)
        let targetNorm = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let match = sections.first(where: { $0.heading == targetNorm }) ?? sections.first(where: { $0.qid == targetNorm }) else {
            return false
        }
        var newLines = Array(lines[..<match.startLine])
        newLines.append(contentsOf: lines[match.endLine...])
        var newText = newLines.joined()
        let collapseRegex = try! NSRegularExpression(pattern: #"\n{3,}"#)
        newText = collapseRegex.stringByReplacingMatches(
            in: newText,
            range: NSRange(newText.startIndex..., in: newText),
            withTemplate: "\n\n"
        )
        while newText.hasSuffix("\n") || newText.hasSuffix("\r") || newText.hasSuffix(" ") || newText.hasSuffix("\t") {
            newText.removeLast()
        }
        newText.append("\n")
        try newText.write(to: qPath, atomically: true, encoding: .utf8)
        return true
    }

    public static func isOptionHeading(_ heading: String) -> Bool {
        firstMatch(optionRegex, in: heading) != nil
    }

    public static func gitChangedPaths(cwd: URL? = nil) throws -> [String] {
        let res = try ProcessRunner.git(["status", "--porcelain", "-uall"], cwd: cwd, check: true)
        var paths: [String] = []
        for raw in res.stdout.components(separatedBy: "\n") {
            guard raw.count >= 4 else { continue }
            var p = String(raw.dropFirst(3))
            if let arrow = p.range(of: " -> ") {
                p = String(p[arrow.upperBound...])
            }
            if p.hasPrefix("\"") && p.hasSuffix("\"") && p.count >= 2 {
                p = String(p.dropFirst().dropLast())
            }
            paths.append(p)
        }
        return paths
    }

    public static func hashRelativePath(_ relPath: String, cwd: URL) -> String {
        let url = cwd.appendingPathComponent(relPath)
        let fm = FileManager.default
        if PlatformUtils.isSymlink(url) {
            return "SYMLINK:" + (PlatformUtils.readSymlink(url) ?? "")
        }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return "DELETED"
        }
        if isDir.boolValue { return "DIR" }
        return (try? SHA256.hex(fileAt: url)) ?? "UNREADABLE"
    }

    public static func collectDisallowedState(allowGlobs: [String], cwd: URL) throws -> [String: String] {
        let effectiveAllow = allowGlobs + ["planning/run/**"]
        var state: [String: String] = [:]
        for raw in try gitChangedPaths(cwd: cwd) {
            let norm = FileUtilities.normalizeRelativePath(raw)
            if norm.isEmpty { continue }
            if effectiveAllow.contains(where: { HarnessConfig.matchGlob(path: norm, pattern: $0) }) {
                continue
            }
            state[norm] = hashRelativePath(norm, cwd: cwd)
        }
        return state
    }

    public static func buildChatBrief(
        qPath: URL,
        arbiterPath: URL?,
        baseCommit: String,
        includeWording: Bool,
        cwd: URL? = nil,
        questionsRel: String = "planning/QUESTIONS.md",
        runID: String = "",
        baseBranch: String = "main"
    ) -> String {
        var parts: [String] = []
        if includeWording {
            parts.append("Please apply these wording-only spec notes from the automated run.")
        } else {
            parts.append("I need a design decision for an open question from the automated run.")
        }
        if !runID.isEmpty {
            parts.append("")
            parts.append("- **Parallel run:** `\(runID)` (branch `auto/\(runID)`)")
            parts.append("- **Read-only run mirror on `\(baseBranch)`:** `planning/run/active/\(runID)/` (plan, tasks, questions, arbiter analysis, review)")
        }
        parts.append("")

        if !baseCommit.isEmpty,
           let res = try? ProcessRunner.git(["log", "--oneline", "\(baseCommit)..HEAD", "--", "docs/spec"], cwd: cwd, check: false) {
            let commits = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !commits.isEmpty {
                parts.append("### Spec sync notice")
                parts.append("`docs/spec/` was updated on this branch since planning started. Please re-read the affected files before answering:")
                parts.append("```text")
                parts.append(commits)
                parts.append("```")
                parts.append("")
            }
        }

        if let arbiterPath, FileManager.default.fileExists(atPath: arbiterPath.path),
           let txt = try? String(contentsOf: arbiterPath, encoding: .utf8) {
            parts.append("### Spec Arbiter analysis")
            parts.append(txt.trimmingCharacters(in: .whitespacesAndNewlines))
            parts.append("")
        }

        var matchedQIDs: [String] = []
        if FileManager.default.fileExists(atPath: qPath.path),
           let txt = try? String(contentsOf: qPath, encoding: .utf8) {
            let targetSev = includeWording ? "wording" : "blocking"
            let matched = parseQuestions(txt).filter { $0.severity == targetSev }
            if !matched.isEmpty {
                matchedQIDs = matched.map(\.qid)
                parts.append("### Open \(targetSev) question(s) in `\(questionsRel)`")
                for sec in matched {
                    parts.append(sec.body.trimmingCharacters(in: .whitespacesAndNewlines))
                    parts.append("")
                }
            }
        }

        parts.append("### What to do")
        if !runID.isEmpty {
            if includeWording {
                parts.append("1. Apply each wording fix to the relevant file(s) in `docs/spec/` on `\(baseBranch)`.")
                parts.append("2. Have the developer commit the `docs/spec/` changes on `\(baseBranch)`.")
                parts.append("3. Do **not** edit `\(questionsRel)` in the worktree — call `harness_resolve_question(slug: \"\(runID)\", question_id: \"all-wording\")` via MCP, or let the developer press Enter in the terminal to sync `docs/spec/` from `\(baseBranch)` into `auto/\(runID)` and clear the notes automatically.")
            } else {
                let qExample = matchedQIDs.first ?? "Q1"
                parts.append("1. Update the relevant file(s) in `docs/spec/` (and `docs/spec/DECISIONS.md` only if this is a permanent architectural/product ruling) on `\(baseBranch)`.")
                parts.append("2. Have the developer commit the `docs/spec/` changes on `\(baseBranch)`.")
                parts.append("3. Do **not** edit `\(questionsRel)` in the worktree — call `harness_resolve_question(slug: \"\(runID)\", question_id: \"\(qExample)\")` via MCP, or let the developer press Enter in the terminal to sync `docs/spec/` from `\(baseBranch)` into `auto/\(runID)` and clear the question automatically.")
            }
        } else if includeWording {
            parts.append("1. Apply each wording fix to the relevant file(s) in `docs/spec/`.")
            parts.append("2. Remove the applied wording entries from `\(questionsRel)`.")
        } else {
            parts.append("1. Update the relevant file(s) in `docs/spec/` (and `docs/spec/DECISIONS.md` only if this is a permanent architectural/product ruling).")
            parts.append("2. Remove the answered entry (or entries) from `\(questionsRel)`.")
        }
        return parts.joined(separator: "\n")
    }
}
