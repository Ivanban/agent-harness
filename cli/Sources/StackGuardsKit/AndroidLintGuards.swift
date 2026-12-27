import Foundation
import HarnessCore

public enum AndroidLintGuards {
    public static func check(
        repoRoot: URL,
        sourceDirs: [String]? = nil
    ) -> [LintFinding] {
        let fm = FileManager.default
        let resolvedRoot = repoRoot.standardizedFileURL.resolvingSymlinksInPath()

        let dirs: [URL]
        if let sourceDirs, !sourceDirs.isEmpty {
            dirs = sourceDirs.compactMap { raw in
                let cleaned = FileUtilities.normalizeRelativePath(raw)
                let url = resolvedRoot.appendingPathComponent(cleaned)
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue ? url : nil
            }
        } else {
            dirs = discoverSrcMainDirs(under: resolvedRoot)
        }

        guard !dirs.isEmpty else { return [] }

        let files = FileUtilities.walkFiles(
            roots: dirs,
            skipDirNames: [".git", ".gradle", ".harness", "build"],
            allowedExtensions: ["kt", "kts"]
        ).sorted {
            FileUtilities.relativePath(from: resolvedRoot, to: $0) < FileUtilities.relativePath(from: resolvedRoot, to: $1)
        }

        let rules: [(NSRegularExpression, String)] = [
            (try! NSRegularExpression(pattern: #"ktlint-disable"#), "Do not use ktlint-disable; fix the formatting violation instead."),
            (try! NSRegularExpression(pattern: #"@SuppressLint\s*\("#), "Do not use @SuppressLint in production code; fix the lint issue instead."),
            (try! NSRegularExpression(pattern: #"@Suppress\s*\("#), "Do not use @Suppress in production code; fix the underlying warning instead."),
            (try! NSRegularExpression(pattern: #"\bGlobalScope\b"#), "Do not use GlobalScope; use structured concurrency with an injected scope."),
        ]

        var findings: [LintFinding] = []
        for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let relPath = FileUtilities.relativePath(from: resolvedRoot, to: file)
            let displayPath = "\(resolvedRoot.path)/\(relPath)"
            let lines = text.components(separatedBy: "\n")

            for (idx, line) in lines.enumerated() {
                let lineNum = idx + 1
                let nsRange = NSRange(line.startIndex..., in: line)
                for (regex, message) in rules {
                    if regex.firstMatch(in: line, range: nsRange) != nil {
                        findings.append(LintFinding(path: displayPath, line: lineNum, message: message))
                    }
                }
            }
        }
        return findings
    }

    private static func discoverSrcMainDirs(under root: URL) -> [URL] {
        let fm = FileManager.default
        let skip: Set<String> = [".git", ".gradle", ".harness", "build"]
        var found: [URL] = []

        func walk(_ dir: URL, depth: Int) {
            if depth > 4 { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else { return }

            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard vals?.isSymbolicLink != true, vals?.isDirectory == true else { continue }
                let name = item.lastPathComponent
                if skip.contains(name) { continue }

                let rel = FileUtilities.relativePath(from: root, to: item)
                if rel.hasSuffix("/src/main") || rel == "src/main" {
                    found.append(item)
                } else {
                    walk(item, depth: depth + 1)
                }
            }
        }

        walk(root, depth: 1)
        return found.sorted { $0.path < $1.path }
    }
}
