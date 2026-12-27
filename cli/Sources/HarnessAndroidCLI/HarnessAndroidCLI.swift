import ArgumentParser
import Foundation
import HarnessCore
import StackGuardsKit

@main
struct HarnessAndroidCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "harness-android",
        abstract: "Android / Kotlin stack tooling for agent-harness.",
        version: HarnessVersion.current,
        subcommands: [LintGuards.self]
    )

    struct LintGuards: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "lint-guards",
            abstract: "Run Android / Kotlin static-check guards."
        )

        @Argument(help: "Optional directories to scan (overrides LINT_SOURCE_DIRS).")
        var dirs: [String] = []

        mutating func run() throws {
            let env = ProcessInfo.processInfo.environment
            let repoRoot = FileUtilities.resolveRepoRoot(environment: env)
            let sourceDirs: [String]?
            if !dirs.isEmpty {
                sourceDirs = dirs
            } else if let envDirs = env["LINT_SOURCE_DIRS"], !envDirs.trimmingCharacters(in: .whitespaces).isEmpty {
                sourceDirs = envDirs.split(whereSeparator: \.isWhitespace).map(String.init)
            } else {
                sourceDirs = nil
            }

            let findings = AndroidLintGuards.check(repoRoot: repoRoot, sourceDirs: sourceDirs)
            for finding in findings {
                print(finding.formatted)
            }
            if !findings.isEmpty {
                throw ExitCode.failure
            }
        }
    }
}
