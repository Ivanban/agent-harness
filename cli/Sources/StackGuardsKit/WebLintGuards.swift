import Foundation
import HarnessCore

public enum WebLintGuards {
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
            let src = resolvedRoot.appendingPathComponent("src")
            var isDir: ObjCBool = false
            dirs = (fm.fileExists(atPath: src.path, isDirectory: &isDir) && isDir.boolValue) ? [src] : []
        }

        guard !dirs.isEmpty else { return [] }

        let files = FileUtilities.walkFiles(
            roots: dirs,
            skipDirNames: ["__tests__", "node_modules", ".next"],
            allowedExtensions: ["ts", "tsx"],
            excludeSuffixes: [".test.ts", ".test.tsx", ".spec.ts", ".spec.tsx"]
        ).sorted {
            FileUtilities.relativePath(from: resolvedRoot, to: $0) < FileUtilities.relativePath(from: resolvedRoot, to: $1)
        }

        let tsIgnoreRegex = try! NSRegularExpression(pattern: #"@ts-(ignore|nocheck)"#)
        let consoleLogRegex = try! NSRegularExpression(pattern: #"console\.log\("#)
        let processEnvRegex = try! NSRegularExpression(pattern: #"process\.env\.([A-Za-z0-9_]*)"#)

        var findings: [LintFinding] = []
        for file in files {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let relPath = FileUtilities.relativePath(from: resolvedRoot, to: file)
            let displayPath = "\(resolvedRoot.path)/\(relPath)"
            let lines = text.components(separatedBy: "\n")

            let isUiOrRoute = relPath.hasPrefix("src/app/") || relPath.hasPrefix("src/components/")
            let isComponent = relPath.hasPrefix("src/components/")

            for (idx, line) in lines.enumerated() {
                let lineNum = idx + 1
                let nsRange = NSRange(line.startIndex..., in: line)

                if line.contains("eslint-disable") {
                    findings.append(LintFinding(
                        path: displayPath,
                        line: lineNum,
                        message: "Do not use eslint-disable in production code; fix the underlying lint violation instead."
                    ))
                }
                if tsIgnoreRegex.firstMatch(in: line, range: nsRange) != nil {
                    findings.append(LintFinding(
                        path: displayPath,
                        line: lineNum,
                        message: "Do not use @ts-ignore or @ts-nocheck in production code; fix the TypeScript error instead."
                    ))
                }
                if line.contains("dangerouslySetInnerHTML") {
                    findings.append(LintFinding(
                        path: displayPath,
                        line: lineNum,
                        message: "Do not use dangerouslySetInnerHTML in production code (XSS risk)."
                    ))
                }
                if isUiOrRoute, consoleLogRegex.firstMatch(in: line, range: nsRange) != nil {
                    findings.append(LintFinding(
                        path: displayPath,
                        line: lineNum,
                        message: "Do not leave console.log() in UI/route code; remove debug logs or use a structured logger."
                    ))
                }
                if isComponent {
                    let matches = processEnvRegex.matches(in: line, range: nsRange)
                    for match in matches {
                        if let keyRange = Range(match.range(at: 1), in: line) {
                            let key = String(line[keyRange])
                            if !key.hasPrefix("NEXT_PUBLIC_") {
                                findings.append(LintFinding(
                                    path: displayPath,
                                    line: lineNum,
                                    message: "Do not read non-NEXT_PUBLIC_ process.env values in src/components/; pass server data via props or API routes."
                                ))
                                break
                            }
                        }
                    }
                }
            }
        }
        return findings
    }
}
