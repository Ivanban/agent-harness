import Foundation

/// Extracts active-round Results rows from a QA markdown file.
public enum QAResults {
    public struct Row: Equatable, Hashable, Sendable {
        public let number: String
        public let result: String
        public let hasComment: Int

        public init(number: String, result: String, hasComment: Int) {
            self.number = number
            self.result = result
            self.hasComment = hasComment
        }
    }

    public struct ResultsTable: Sendable {
        public let heading: String
        public let headingLine: Int
        public let line: Int
        public let rows: [Row]
        public let isMain: Bool
        public let roundNum: Int?
    }

    private static let fenceRegex = try! NSRegularExpression(pattern: #"^\s*(```|~~~)"#)
    private static let headingRegex = try! NSRegularExpression(pattern: #"^(#{2,3})\s+(.*?)\s*$"#)
    private static let mainResultsRegex = try! NSRegularExpression(pattern: #"^results\b"#, options: .caseInsensitive)
    private static let roundRegex = try! NSRegularExpression(pattern: #"\bround\s+(\d+)\b"#, options: .caseInsensitive)
    private static let addedByReviewRegex = try! NSRegularExpression(pattern: #"^added\s+by\s+review\b"#, options: .caseInsensitive)
    private static let qaTagRegex = try! NSRegularExpression(pattern: #"\bqa(\d+)-"#, options: .caseInsensitive)
    private static let resultsCol3Regex = try! NSRegularExpression(pattern: #"\b(pass|fail|result|status)\b"#, options: .caseInsensitive)
    private static let sepCellRegex = try! NSRegularExpression(pattern: #"^:?-{1,}:?$"#)
    private static let useCaseNumRegex = try! NSRegularExpression(pattern: #"^\d+$"#)

    public static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        var cells: [String] = []
        var buf = ""
        var escaped = false
        for ch in s {
            if escaped {
                buf.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(buf.trimmingCharacters(in: .whitespaces))
                buf = ""
            } else {
                buf.append(ch)
            }
        }
        if escaped { buf.append("\\") }
        cells.append(buf.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func matches(_ regex: NSRegularExpression, _ s: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
    }

    private static func isSeparatorRow(_ line: String) -> Bool {
        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.contains("|") else { return false }
        let cells = splitTableRow(s)
        return !cells.isEmpty && cells.allSatisfy { matches(sepCellRegex, $0) != nil }
    }

    private static func isResultsHeader(_ cells: [String]) -> Bool {
        cells.count >= 3
            && cells[0] == "#"
            && matches(resultsCol3Regex, cells[2]) != nil
    }

    public static func parseResultsTables(_ text: String) -> [ResultsTable] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var tables: [ResultsTable] = []
        var inFence = false
        var fenceMarker = ""
        var heading = ""
        var headingLine = 0
        var i = 0
        let n = lines.count

        while i < n {
            let line = lines[i]
            if let fm = matches(fenceRegex, line), let r = Range(fm.range(at: 1), in: line) {
                let marker = String(line[r])
                if !inFence {
                    inFence = true
                    fenceMarker = marker
                } else if marker == fenceMarker {
                    inFence = false
                    fenceMarker = ""
                }
                i += 1
                continue
            }
            if inFence {
                i += 1
                continue
            }

            if let hm = matches(headingRegex, line),
               let r1 = Range(hm.range(at: 1), in: line),
               let r2 = Range(hm.range(at: 2), in: line) {
                let level = line[r1].count
                let title = String(line[r2]).trimmingCharacters(in: .whitespaces)
                if level == 2 || matches(mainResultsRegex, title) != nil || matches(addedByReviewRegex, title) != nil {
                    heading = title
                    headingLine = i + 1
                }
                i += 1
                continue
            }

            if line.trimmingCharacters(in: .whitespaces).hasPrefix("|"),
               i + 1 < n,
               isSeparatorRow(lines[i + 1]) {
                let headerCells = splitTableRow(line)
                if isResultsHeader(headerCells) {
                    let tableLine = i + 1
                    var rows: [Row] = []
                    i += 2
                    while i < n && lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("|") {
                        let cells = splitTableRow(lines[i])
                        if let first = cells.first, matches(useCaseNumRegex, first) != nil {
                            let result = cells.count >= 3 ? cells[2].lowercased() : ""
                            let comment = cells.dropFirst(3).filter { !$0.isEmpty }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
                            rows.append(Row(number: first, result: result, hasComment: comment.isEmpty ? 0 : 1))
                        }
                        i += 1
                    }

                    let isMain = matches(mainResultsRegex, heading) != nil
                    let roundNum: Int?
                    if isMain {
                        if let rm = matches(roundRegex, heading), let rr = Range(rm.range(at: 1), in: heading) {
                            roundNum = Int(heading[rr])
                        } else {
                            roundNum = 1
                        }
                    } else {
                        if let qm = matches(qaTagRegex, heading), let qr = Range(qm.range(at: 1), in: heading), let m = Int(heading[qr]) {
                            roundNum = m + 1
                        } else {
                            roundNum = nil
                        }
                    }

                    tables.append(ResultsTable(
                        heading: heading,
                        headingLine: headingLine > 0 ? headingLine : tableLine,
                        line: tableLine,
                        rows: rows,
                        isMain: isMain,
                        roundNum: roundNum
                    ))
                    continue
                }
            }
            i += 1
        }
        return tables
    }

    public static func activeRows(_ text: String) -> [Row] {
        let tables = parseResultsTables(text)
        guard !tables.isEmpty else { return [] }

        let mainTables = tables.filter(\.isMain)
        let supplementalTables = tables.filter { !$0.isMain }

        let activeRound: Int
        let activeMain: [ResultsTable]
        let earlierMain: [ResultsTable]
        let activeMainMinLine: Int

        if !mainTables.isEmpty {
            activeRound = mainTables.map { $0.roundNum ?? 1 }.max() ?? 1
            activeMain = mainTables.filter { ($0.roundNum ?? 1) == activeRound }
            earlierMain = mainTables.filter { ($0.roundNum ?? 1) < activeRound }
            activeMainMinLine = activeMain.map(\.headingLine).min() ?? 0
        } else {
            activeRound = 1
            activeMain = []
            earlierMain = []
            activeMainMinLine = 0
        }

        var rowsOut: [Row] = []
        var emitted = Set<Row>()
        var activeMainNums = Set<String>()
        let earlierMainNums = Set(earlierMain.flatMap { $0.rows.map(\.number) })

        for t in activeMain {
            for row in t.rows {
                activeMainNums.insert(row.number)
                rowsOut.append(row)
                emitted.insert(row)
            }
        }

        for t in supplementalTables {
            if activeRound == 1 {
                for row in t.rows where !emitted.contains(row) {
                    rowsOut.append(row)
                    emitted.insert(row)
                }
                continue
            }

            if let rNum = t.roundNum {
                if rNum < activeRound { continue }
                for row in t.rows where !activeMainNums.contains(row.number) && !emitted.contains(row) {
                    rowsOut.append(row)
                    emitted.insert(row)
                }
                continue
            }

            if t.line < activeMainMinLine { continue }

            let tableNums = Set(t.rows.map(\.number))
            let knownNums = activeMainNums.union(earlierMainNums)
            if !tableNums.isDisjoint(with: knownNums) {
                for row in t.rows where !knownNums.contains(row.number) && row.result.isEmpty && !emitted.contains(row) {
                    rowsOut.append(row)
                    emitted.insert(row)
                }
            } else {
                for row in t.rows where !emitted.contains(row) {
                    rowsOut.append(row)
                    emitted.insert(row)
                }
            }
        }
        return rowsOut
    }
}
