import ArgumentParser
import Foundation
import HarnessCore
import IOSKit

@main
struct HarnessIOSCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "harness-ios",
        abstract: "iOS / Swift stack tooling for agent-harness (SwiftSyntax-powered).",
        version: HarnessVersion.current,
        subcommands: [
            Lint.self,
            CheckViewBody.self,
            CheckNestedQualification.self,
            CheckViewTypeOrder.self,
            SlotEnvCmd.self,
            PickSimulatorCmd.self,
            ReviewContextCmd.self,
            UpdateSkillsCmd.self,
        ]
    )

    struct Lint: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "lint",
            abstract: "Run SwiftLint (--strict), SW7/SW11/SW12 SwiftSyntax checks, XCTest ban, and SW6 line limit."
        )

        @Option(name: .long, help: "Path to stacks/ios-swift directory (defaults to .harness/stacks/ios-swift).")
        var stackDir: String?

        @Option(name: .long, help: "Maximum top-level bindings in View body (SW11).")
        var maxBindings: Int?

        mutating func run() throws {
            let env = ProcessInfo.processInfo.environment
            let repoRoot = FileUtilities.resolveRepoRoot(environment: env)
            let resolvedStackDir: URL
            if let stackDir {
                resolvedStackDir = URL(fileURLWithPath: stackDir)
            } else if let envStack = env["HARNESS_IOS_STACK_DIR"], !envStack.isEmpty {
                resolvedStackDir = URL(fileURLWithPath: envStack)
            } else {
                resolvedStackDir = repoRoot.appendingPathComponent(".harness/stacks/ios-swift")
            }

            let sourceDirs = (env["SWIFTLINT_SOURCE_DIRS"] ?? "")
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            let testDirs = (env["SWIFTLINT_TEST_DIRS"] ?? "")
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            let previewPath = env["PREVIEW_SUPPORT_PATH"]
            let limit = maxBindings
                ?? env["VIEW_BODY_MAX_BINDINGS"].flatMap(Int.init)
                ?? ViewBodyChecker.defaultMaxBindings

            let code = IOSLintRunner.run(options: .init(
                repoRoot: repoRoot,
                stackDir: resolvedStackDir,
                sourceDirs: sourceDirs,
                testDirs: testDirs,
                previewSupportPath: previewPath,
                maxViewBodyBindings: limit,
                environment: env
            ))
            if code != 0 {
                throw ExitCode(code)
            }
        }
    }

    struct CheckViewBody: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "check-view-body",
            abstract: "Check SwiftUI View bodies for heavy let preambles and inline closure bindings (SW11)."
        )

        @Option(name: .long, help: "Maximum top-level bindings in View body (default: 3).")
        var maxBindings: Int?

        @Argument(help: "Swift files or directories to scan.")
        var paths: [String]

        mutating func run() throws {
            let env = ProcessInfo.processInfo.environment
            let limit = maxBindings
                ?? env["VIEW_BODY_MAX_BINDINGS"].flatMap(Int.init)
                ?? ViewBodyChecker.defaultMaxBindings
            let urls = paths.map { URL(fileURLWithPath: $0) }
            let findings = ViewBodyChecker.check(paths: urls, maxBindings: limit)
            for f in findings { print(f.formatted) }
            if !findings.isEmpty { throw ExitCode.failure }
        }
    }

    struct CheckNestedQualification: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "check-nested-qualification",
            abstract: "Check for redundant enclosing-type or Self prefixes on nested Swift types (SW7)."
        )

        @Argument(help: "Swift files or directories to scan.")
        var paths: [String]

        mutating func run() throws {
            let urls = paths.map { URL(fileURLWithPath: $0) }
            let findings = NestedQualificationChecker.check(paths: urls)
            for f in findings { print(f.formatted) }
            if !findings.isEmpty { throw ExitCode.failure }
        }
    }

    struct CheckViewTypeOrder: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "check-view-type-order",
            abstract: "Check SwiftUI View-first nested type ordering (SW12)."
        )

        @Argument(help: "Swift files or directories to scan.")
        var paths: [String]

        mutating func run() throws {
            let urls = paths.map { URL(fileURLWithPath: $0) }
            let findings = ViewTypeOrderChecker.check(paths: urls)
            for f in findings { print(f.formatted) }
            if !findings.isEmpty { throw ExitCode.failure }
        }
    }

    struct SlotEnvCmd: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "slot-env",
            abstract: "Assign an isolated iOS Simulator and UI_TEST_WORKERS cap per parallel slot."
        )

        mutating func run() throws {
            do {
                let result = try SlotEnv.evaluate()
                for line in result.lines {
                    print(line)
                }
            } catch {
                PlatformUtils.writeStderr("error: \(error)\n")
                throw ExitCode.failure
            }
        }
    }

    struct PickSimulatorCmd: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "pick-simulator",
            abstract: "Select an available iOS Simulator and print udid|name|version."
        )

        @Option(name: .long) var iosVersion: String = "27"
        @Option(name: .long) var preferred: String = "iPhone 17 Pro"
        @Option(name: .long) var pinnedUdid: String = ""

        mutating func run() throws {
            do {
                let out = try SlotEnv.pickSimulator(
                    iosVersion: iosVersion,
                    preferred: preferred,
                    pinnedUDID: pinnedUdid
                )
                print(out)
            } catch {
                PlatformUtils.writeStderr("error: \(error)\n")
                throw ExitCode.failure
            }
        }
    }

    struct ReviewContextCmd: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "review-context",
            abstract: "Emit the active worktree's Xcode workspace/project path for the Reviewer prompt."
        )

        mutating func run() throws {
            let env = ProcessInfo.processInfo.environment
            let root = env["HARNESS_PROJECT_ROOT"].map { URL(fileURLWithPath: $0) }
                ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            if let line = ReviewContext.render(projectRoot: root) {
                print(line)
            }
        }
    }

    struct UpdateSkillsCmd: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "update-skills",
            abstract: "Copy Xcode-bundled Apple agent skills into .agents/skills/."
        )

        @Argument(help: "Optional path to Xcode.app.")
        var xcodeApp: String?

        mutating func run() throws {
            let env = ProcessInfo.processInfo.environment
            let repoRoot = FileUtilities.resolveRepoRoot(environment: env)
            let skillsRaw = env["SKILLS"] ?? "swiftui-specialist"
            let skills = skillsRaw.split(whereSeparator: \.isWhitespace).map(String.init)
            do {
                let msg = try UpdateSkills.run(
                    projectRoot: repoRoot,
                    skills: skills,
                    xcodeAppPath: xcodeApp,
                    environment: env
                )
                print(msg)
            } catch {
                PlatformUtils.writeStderr("error: \(error)\n")
                throw ExitCode.failure
            }
        }
    }
}
