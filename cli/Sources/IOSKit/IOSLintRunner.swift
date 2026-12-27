import Foundation
import HarnessCore

/// Orchestrates all iOS static checks: SwiftLint, swiftlint:disable ban, SW11, SW7, SW12, XCTest ban, SW6.
public enum IOSLintRunner {
    public struct Options: Sendable {
        public let repoRoot: URL
        public let stackDir: URL
        public let sourceDirs: [String]
        public let testDirs: [String]
        public let previewSupportPath: String?
        public let maxViewBodyBindings: Int
        public let environment: [String: String]

        public init(
            repoRoot: URL,
            stackDir: URL,
            sourceDirs: [String],
            testDirs: [String],
            previewSupportPath: String?,
            maxViewBodyBindings: Int = ViewBodyChecker.defaultMaxBindings,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) {
            self.repoRoot = repoRoot
            self.stackDir = stackDir
            self.sourceDirs = sourceDirs
            self.testDirs = testDirs
            self.previewSupportPath = previewSupportPath
            self.maxViewBodyBindings = maxViewBodyBindings
            self.environment = environment
        }
    }

    public static func run(options: Options) -> Int32 {
        let fm = FileManager.default
        let repoRoot = options.repoRoot.standardizedFileURL.resolvingSymlinksInPath()

        var env = options.environment
        let existingPath = env["PATH"] ?? ""
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existingPath)"

        let baseConfig = options.stackDir.appendingPathComponent("swiftlint-base.yml")
        let projectConfig = repoRoot.appendingPathComponent(".swiftlint.yml")

        var status: Int32 = 0

        // 1. SwiftLint (--strict)
        if ProcessRunner.findExecutable("swiftlint", environment: env) != nil {
            var args = ["lint", "--strict", "--quiet", "--config", baseConfig.path]
            if fm.fileExists(atPath: projectConfig.path) {
                args.append(contentsOf: ["--config", projectConfig.path])
            }
            do {
                let code = try ProcessRunner.runPassthrough(
                    executable: "swiftlint",
                    arguments: args,
                    cwd: repoRoot,
                    environment: env
                )
                if code != 0 { status = 1 }
            } catch {
                PlatformUtils.writeStderr("error: failed to run swiftlint: \(error)\n")
                status = 1
            }
        } else {
            PlatformUtils.writeStderr("error: SwiftLint is not installed. Install it with 'brew install swiftlint'.\n")
            status = 1
        }

        // 2. Disallow swiftlint:disable + run SW11, SW7, SW12 on source dirs
        if !options.sourceDirs.isEmpty {
            let sourceURLs = options.sourceDirs.map { repoRoot.appendingPathComponent($0) }
            let swiftFiles = FileUtilities.walkFiles(
                roots: sourceURLs,
                skipDirNames: [".build", "DerivedData", ".git"],
                allowedExtensions: ["swift"]
            )

            for file in swiftFiles {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                let rel = FileUtilities.relativePath(from: repoRoot, to: file)
                for (idx, line) in text.components(separatedBy: "\n").enumerated() {
                    if line.contains("swiftlint:disable") {
                        print("\(repoRoot.path)/\(rel):\(idx + 1):1: error: Do not use swiftlint:disable; fix the violation instead.")
                        status = 1
                    }
                }
            }

            let sw11 = ViewBodyChecker.check(paths: sourceURLs, maxBindings: options.maxViewBodyBindings)
            for f in sw11 { print(f.formatted); status = 1 }

            let sw7 = NestedQualificationChecker.check(paths: sourceURLs)
            for f in sw7 { print(f.formatted); status = 1 }

            let sw12 = ViewTypeOrderChecker.check(paths: sourceURLs)
            for f in sw12 { print(f.formatted); status = 1 }
        }

        // 3. Unit tests use Swift Testing (import Testing), never XCTest.
        if !options.testDirs.isEmpty {
            let testURLs = options.testDirs.map { repoRoot.appendingPathComponent($0) }
            let testFiles = FileUtilities.walkFiles(
                roots: testURLs,
                skipDirNames: [".build", "DerivedData", ".git"],
                allowedExtensions: ["swift"]
            )
            let xcTestRegex = try! NSRegularExpression(pattern: #"^[ \t]*import[ \t]+XCTest\b"#)
            for file in testFiles {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                let rel = FileUtilities.relativePath(from: repoRoot, to: file)
                for (idx, line) in text.components(separatedBy: "\n").enumerated() {
                    let nsRange = NSRange(line.startIndex..., in: line)
                    if xcTestRegex.firstMatch(in: line, range: nsRange) != nil {
                        print("\(repoRoot.path)/\(rel):\(idx + 1):1: error: Use Swift Testing (import Testing) instead of XCTest.")
                        status = 1
                    }
                }
            }
        }

        // 4. Keep PreviewSupport.swift <= 400 lines (SW6).
        if let previewRel = options.previewSupportPath, !previewRel.isEmpty {
            let previewURL = repoRoot.appendingPathComponent(previewRel)
            if let text = try? String(contentsOf: previewURL, encoding: .utf8) {
                let lineCount = text.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) }
                if lineCount > 400 {
                    print("\(previewURL.path):\(lineCount):1: error: PreviewSupport.swift has \(lineCount) lines (limit 400); split into Debug/PreviewSupport+<Topic>.swift (SW6).")
                    status = 1
                }
            }
        }

        return status
    }
}
