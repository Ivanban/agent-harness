import ArgumentParser
import Foundation
import HarnessCore

@main
struct HarnessCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "harness",
        abstract: "Spec-driven multi-agent development harness CLI.",
        version: HarnessVersion.current,
        subcommands: [
            InitCmd.self,
            SyncCmd.self,
            UpdateCmd.self,
            DoctorCmd.self,
            ConfigCmd.self,
            RunsCmd.self,
            ArbiterCmd.self,
            QAResultsCmd.self,
            CheckCmd.self,
            CleanRunCmd.self,
            FollowLogCmd.self,
            RunPlanCmd.self,
            MCPCmd.self,
        ]
    )
}

// MARK: - init

struct InitCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Non-destructively initialize a new or existing project to use agent-harness."
    )

    @Option(name: .long, help: "Stack pack to apply (e.g. ios-swift, web-ts, android-kotlin, none).")
    var stack: String = "none"

    @Option(name: .long, help: "Project name (defaults to current directory name).")
    var name: String?

    @Option(name: .long, help: "Harness git repository URL.")
    var repo: String = HarnessConfig.defaultRepo

    @Option(name: .long, help: "Harness git ref (branch, tag, or SHA).")
    var ref: String = HarnessConfig.defaultRef

    @Flag(name: .long, help: "Pin ref in harness.json and vendor from upstream release.")
    var pin: Bool = false

    @Option(name: .long, help: "Source harness checkout directory (defaults to HARNESS_DIR or repo root).")
    var harnessDir: String?

    @Argument(help: "Target project directory (defaults to current directory).")
    var targetDir: String?

    mutating func run() throws {
        let projectRoot = targetDir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let hDir = harnessDir.map { URL(fileURLWithPath: $0) }
            ?? HarnessConfig.findHarnessDir(projectRoot: projectRoot)
        let rc = try InitManager.run(options: .init(
            stack: stack,
            projectName: name,
            repo: repo,
            ref: ref,
            pin: pin,
            harnessDir: hDir,
            projectRoot: projectRoot
        ))
        if rc != 0 { throw ExitCode(rc) }
    }
}

// MARK: - sync

struct SyncCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Synchronize harness-managed files from harness.json + stack.json."
    )

    @Flag(name: .long, help: "Verify files are up to date without writing.")
    var check: Bool = false

    mutating func run() throws {
        let projectRoot = HarnessConfig.findProjectRoot()
        let harnessDir = HarnessConfig.findHarnessDir(projectRoot: projectRoot)
        let rc = try SyncEngine.sync(projectRoot: projectRoot, harnessDir: harnessDir, checkOnly: check)
        if rc != 0 { throw ExitCode(rc) }
    }
}

// MARK: - update

struct UpdateCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Vendor, update, verify, or export .harness/ for a project."
    )

    @Option(name: .long) var project: String?
    @Option(name: .long) var repo: String?
    @Option(name: .long) var ref: String?
    @Flag(name: .long) var pin: Bool = false
    @Option(name: .customLong("from")) var fromDir: String?
    @Flag(name: .long) var local: Bool = false
    @Option(name: .long, help: "Export local .harness/ edits back to DIR.") var export: String?
    @Flag(name: .customLong("export-local"), help: "Export local .harness/ edits to $HARNESS_LOCAL_REPO.") var exportLocal: Bool = false
    @Flag(name: .long) var status: Bool = false
    @Flag(name: .long) var offline: Bool = false
    @Flag(name: .long) var check: Bool = false
    @Flag(name: .long) var force: Bool = false
    @Option(name: .long) var stacks: String?
    @Flag(name: .long) var noSync: Bool = false
    @Flag(name: .long) var noDoctor: Bool = false

    mutating func run() throws {
        let projectRoot = project.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath() }
            ?? HarnessConfig.findProjectRoot()
        let rc: Int32
        if check {
            rc = UpdateManager.check(projectRoot: projectRoot)
        } else if status {
            rc = UpdateManager.status(projectRoot: projectRoot, offline: offline)
        } else if export != nil || exportLocal {
            rc = try UpdateManager.exportEdits(projectRoot: projectRoot, destArg: export)
        } else {
            rc = try UpdateManager.update(
                options: .init(
                    project: project,
                    repo: repo,
                    ref: ref,
                    pin: pin,
                    fromDir: fromDir,
                    local: local,
                    force: force,
                    stacks: stacks,
                    noSync: noSync,
                    noDoctor: noDoctor
                ),
                projectRoot: projectRoot
            )
        }
        if rc != 0 { throw ExitCode(rc) }
    }
}

// MARK: - doctor

struct DoctorCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Verify CLI prerequisites, skills, MCP servers, and stack setup."
    )

    mutating func run() throws {
        let projectRoot = HarnessConfig.findProjectRoot()
        let harnessDir = HarnessConfig.findHarnessDir(projectRoot: projectRoot)
        let rc = try Doctor.run(projectRoot: projectRoot, harnessDir: harnessDir)
        if rc != 0 { throw ExitCode(rc) }
    }
}

// MARK: - config

struct ConfigCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Inspect merged harness configuration or enforce role path boundaries.",
        subcommands: [ShellEnv.self, JSONDump.self, VerifyPaths.self]
    )

    struct ShellEnv: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "shell-env")
        mutating func run() throws {
            let cfg = try HarnessConfig.loadMerged()
            for (k, v) in cfg.shellEnvPairs() {
                print("\(k)=\(ShellQuote.quote(v))")
            }
        }
    }

    struct JSONDump: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "json")
        mutating func run() throws {
            let cfg = try HarnessConfig.loadMerged()
            print(try PlatformUtils.prettyJSON(cfg.toDictionary(), sortedKeys: false), terminator: "")
        }
    }

    struct VerifyPaths: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "verify-paths")
        @Argument var role: String
        @Argument var taskFile: String = ""

        mutating func run() throws {
            let cfg = try HarnessConfig.loadMerged()
            let stdinData = FileHandle.standardInput.readDataToEndOfFile()
            let raw = String(decoding: stdinData, as: UTF8.self)
            let paths = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            let bad = try cfg.verifyPaths(role: role, taskFile: taskFile, paths: paths)
            if !bad.isEmpty {
                print("error: \(role) modified forbidden path(s):")
                for p in bad { print(p) }
                throw ExitCode.failure
            }
        }
    }
}

// MARK: - qa-results

struct QAResultsCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "qa-results",
        abstract: "Extract active-round Results rows from a QA markdown file."
    )

    @Argument var qaFile: String

    mutating func run() throws {
        let url = URL(fileURLWithPath: qaFile)
        guard FileManager.default.fileExists(atPath: url.path) else {
            PlatformUtils.writeStderr("error: QA file not found: \(qaFile)\n")
            throw ExitCode.failure
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        for row in QAResults.activeRows(text) {
            print("\(row.number)\t\(row.result)\t\(row.hasComment)")
        }
    }
}

// MARK: - arbiter

struct ArbiterCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "arbiter",
        abstract: "Spec Arbiter verdicts, QUESTIONS.md parsing, and tree-boundary checks.",
        subcommands: [
            ExtractResult.self,
            ExtractSection.self,
            ListQuestions.self,
            SnapshotQuestions.self,
            DiffQuestions.self,
            RemoveQuestion.self,
            HasQuestion.self,
            Verdict.self,
            OptionCount.self,
            PrintSummary.self,
            ExtractOption.self,
            PrintWording.self,
            BuildChatBrief.self,
            SnapshotTree.self,
            ChangedSince.self,
            VerifyTree.self,
        ]
    )

    struct ExtractResult: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "extract-result")
        @Argument var logPath: String
        @Argument var outPath: String
        mutating func run() throws {
            let rc = try Arbiter.extractResult(logPath: URL(fileURLWithPath: logPath), outPath: URL(fileURLWithPath: outPath))
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct ExtractSection: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "extract-section")
        @Argument var mdPath: String
        @Argument var headingName: String
        mutating func run() throws {
            let url = URL(fileURLWithPath: mdPath)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { throw ExitCode.failure }
            let target = headingName.trimmingCharacters(in: .whitespaces).lowercased()
            for (heading, body) in Arbiter.parseMarkdownH2(text) {
                if heading.trimmingCharacters(in: .whitespaces).lowercased() == target {
                    print(body)
                    return
                }
            }
            throw ExitCode.failure
        }
    }

    struct ListQuestions: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list-questions")
        @Argument var qPath: String
        @Flag(name: .long) var blocking: Bool = false
        @Flag(name: .long) var wording: Bool = false
        @Flag(name: .long) var all: Bool = false
        mutating func run() throws {
            let url = URL(fileURLWithPath: qPath)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            for sec in Arbiter.parseQuestions(text) {
                if blocking && sec.severity != "blocking" { continue }
                if wording && sec.severity != "wording" { continue }
                print("\(sec.qid)\t\(sec.severity)\t\(sec.heading)")
            }
        }
    }

    struct SnapshotQuestions: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "snapshot-questions")
        @Argument var qPath: String
        mutating func run() throws {
            let url = URL(fileURLWithPath: qPath)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            for sec in Arbiter.parseQuestions(text) where sec.severity == "blocking" {
                print(sec.heading)
            }
        }
    }

    struct DiffQuestions: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "diff-questions")
        @Argument var beforePath: String
        @Argument var qPath: String
        mutating func run() throws {
            var before = Set<String>()
            if let txt = try? String(contentsOf: URL(fileURLWithPath: beforePath), encoding: .utf8) {
                for l in txt.components(separatedBy: "\n") {
                    let s = l.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { before.insert(s) }
                }
            }
            guard let text = try? String(contentsOf: URL(fileURLWithPath: qPath), encoding: .utf8) else { return }
            for sec in Arbiter.parseQuestions(text) where sec.severity == "blocking" && !before.contains(sec.heading) {
                print("\(sec.qid)\t\(sec.heading)")
            }
        }
    }

    struct RemoveQuestion: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "remove-question")
        @Argument var qPath: String
        @Argument var target: String
        mutating func run() throws {
            let removed = try Arbiter.removeQuestion(at: URL(fileURLWithPath: qPath), target: target)
            if !removed { throw ExitCode.failure }
        }
    }

    struct HasQuestion: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "has-question")
        @Argument var qPath: String
        @Argument var target: String
        mutating func run() throws {
            guard let text = try? String(contentsOf: URL(fileURLWithPath: qPath), encoding: .utf8) else { throw ExitCode.failure }
            let norm = target.trimmingCharacters(in: .whitespacesAndNewlines)
            let found = Arbiter.parseQuestions(text).contains { $0.heading == norm || $0.qid == norm }
            if !found { throw ExitCode.failure }
        }
    }

    struct Verdict: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "verdict")
        @Argument var arbiterPath: String
        mutating func run() throws {
            let text = try String(contentsOf: URL(fileURLWithPath: arbiterPath), encoding: .utf8)
            print(Arbiter.parseReport(text).verdict)
        }
    }

    struct OptionCount: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "option-count")
        @Argument var arbiterPath: String
        mutating func run() throws {
            let text = try String(contentsOf: URL(fileURLWithPath: arbiterPath), encoding: .utf8)
            print(Arbiter.parseReport(text).options.count)
        }
    }

    struct PrintSummary: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "print-summary")
        @Argument var arbiterPath: String
        mutating func run() throws {
            let text = try String(contentsOf: URL(fileURLWithPath: arbiterPath), encoding: .utf8)
            let report = Arbiter.parseReport(text)
            print("Arbiter verdict: \(report.verdict)")
            print(String(repeating: "-", count: 60))
            for (heading, body) in report.sections where !Arbiter.isOptionHeading(heading) {
                print("## \(heading)")
                print(body)
                print("")
            }
            for opt in report.options {
                print("[\(opt.number)] \(opt.title)")
                for ln in opt.body.components(separatedBy: "\n") {
                    print("    \(ln)")
                }
                print("")
            }
        }
    }

    struct ExtractOption: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "extract-option")
        @Argument var arbiterPath: String
        @Argument var optionNumber: Int
        mutating func run() throws {
            let text = try String(contentsOf: URL(fileURLWithPath: arbiterPath), encoding: .utf8)
            let report = Arbiter.parseReport(text)
            guard let chosen = report.options.first(where: { $0.number == optionNumber }) else {
                PlatformUtils.writeStderr("error: Option \(optionNumber) not found in \(arbiterPath)\n")
                throw ExitCode.failure
            }
            for (heading, body) in report.sections where !Arbiter.isOptionHeading(heading) {
                print("## \(heading)\n\(body)\n")
            }
            print("## Chosen Option \(chosen.number): \(chosen.title)\n\(chosen.body)")
        }
    }

    struct PrintWording: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "print-wording")
        @Argument var qPath: String
        mutating func run() throws {
            guard let text = try? String(contentsOf: URL(fileURLWithPath: qPath), encoding: .utf8) else { return }
            let secs = Arbiter.parseQuestions(text).filter { $0.severity == "wording" }
            for (i, sec) in secs.enumerated() {
                print("\(i + 1). \(sec.heading)")
                for ln in sec.body.components(separatedBy: "\n").dropFirst() where !ln.trimmingCharacters(in: .whitespaces).isEmpty {
                    print("   \(ln)")
                }
                print("")
            }
        }
    }

    struct BuildChatBrief: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "build-chat-brief")
        @Argument var qPath: String
        @Argument var arbiterPath: String = ""
        @Argument var baseCommit: String = ""
        @Flag(name: .long) var wording: Bool = false
        mutating func run() throws {
            let brief = Arbiter.buildChatBrief(
                qPath: URL(fileURLWithPath: qPath),
                arbiterPath: arbiterPath.isEmpty ? nil : URL(fileURLWithPath: arbiterPath),
                baseCommit: baseCommit,
                includeWording: wording
            )
            print(brief)
        }
    }

    struct SnapshotTree: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "snapshot-tree")
        @Argument var outJSON: String
        @Option(name: .long) var allow: [String] = []
        mutating func run() throws {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let state = try Arbiter.collectDisallowedState(allowGlobs: allow, cwd: cwd)
            let outURL = URL(fileURLWithPath: outJSON)
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PlatformUtils.prettyJSON(state, sortedKeys: true).write(to: outURL, atomically: true, encoding: .utf8)
        }
    }

    struct ChangedSince: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "changed-since")
        @Argument var snapshotJSON: String
        @Option(name: .long) var allow: [String] = []
        mutating func run() throws {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let before = (try HarnessConfig.loadJSONObject(at: URL(fileURLWithPath: snapshotJSON)) as? [String: String]) ?? [:]
            let after = try Arbiter.collectDisallowedState(allowGlobs: allow, cwd: cwd)
            for k in Set(before.keys).union(after.keys).sorted() where before[k] != after[k] {
                print(k)
            }
        }
    }

    struct VerifyTree: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "verify-tree")
        @Argument var snapshotJSON: String
        @Option(name: .long) var allow: [String] = []
        mutating func run() throws {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let before = (try HarnessConfig.loadJSONObject(at: URL(fileURLWithPath: snapshotJSON)) as? [String: String]) ?? [:]
            let after = try Arbiter.collectDisallowedState(allowGlobs: allow, cwd: cwd)
            let bad = Set(before.keys).union(after.keys).sorted().filter { before[$0] != after[$0] }
            if !bad.isEmpty {
                PlatformUtils.writeStderr("error: modified forbidden path(s) outside allowed boundary:\n")
                for p in bad { PlatformUtils.writeStderr("  \(p)\n") }
                throw ExitCode.failure
            }
        }
    }
}

// MARK: - runs

struct RunsCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "runs",
        abstract: "Parallel run worktree slot & lock manager.",
        subcommands: [
            ValidateSlug.self,
            EnsureRun.self,
            LookupRun.self,
            DetectCurrent.self,
            UpdateState.self,
            LockAcquire.self,
            LockRelease.self,
            ListRuns.self,
            Status.self,
            SyncSpecs.self,
            Merge.self,
            Clean.self,
            Prune.self,
        ]
    )

    struct ValidateSlug: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "validate-slug")
        @Argument var slug: String
        mutating func run() throws { try RunsManager.validateSlug(slug) }
    }

    struct EnsureRun: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ensure-run")
        @Argument var slug: String
        @Option(name: .long) var base: String = ""
        @Option(name: .long) var maxSlots: Int = 0
        @Option(name: .long) var worktreeDir: String = ""
        mutating func run() throws {
            let rc = try RunsManager.ensureRun(slug: slug, base: base, maxSlots: maxSlots, worktreeDir: worktreeDir)
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct LookupRun: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "lookup-run")
        @Argument var slug: String
        mutating func run() throws {
            let rc = try RunsManager.lookupRun(slug: slug)
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct DetectCurrent: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "detect-current")
        @Option(name: .long) var cwd: String = ""
        mutating func run() throws {
            let rc = try RunsManager.detectCurrent(cwd: cwd)
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct UpdateState: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "update-state")
        @Argument var slug: String
        @Option(name: .long) var stage: String?
        @Option(name: .long) var task: String?
        @Option(name: .long) var attempt: Int?
        @Option(name: .long) var pid: Int?
        mutating func run() throws {
            let rc = try RunsManager.updateState(slug: slug, stage: stage, task: task, attempt: attempt, pid: pid)
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct LockAcquire: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "lock-acquire")
        @Argument var stage: String
        @Option(name: .long) var pid: Int32
        @Option(name: .customLong("run")) var runID: String = ""
        @Option(name: .long) var timeout: Double = 0.0
        mutating func run() throws {
            let (_, commonDir) = try RunsManager.getRepoTopology()
            let ok = try RunsManager.acquireLock(commonDir: commonDir, stage: stage, ownerPID: pid, runID: runID, timeout: timeout)
            if !ok { throw ExitCode.failure }
        }
    }

    struct LockRelease: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "lock-release")
        @Argument var stage: String
        @Option(name: .long) var pid: Int32?
        mutating func run() throws {
            let (_, commonDir) = try RunsManager.getRepoTopology()
            try RunsManager.releaseLock(commonDir: commonDir, stage: stage, ownerPID: pid)
        }
    }

    struct ListRuns: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list-runs")
        mutating func run() throws {
            let rc = try RunsManager.listRuns()
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "status")
        mutating func run() throws {
            let rc = try RunsManager.status()
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct SyncSpecs: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "sync-specs")
        @Argument var slug: String?
        @Flag(name: .long) var all: Bool = false
        @Flag(name: .long) var force: Bool = false
        mutating func run() throws {
            let rc = try RunsManager.syncSpecs(slug: slug, all: all, force: force)
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct Merge: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "merge")
        @Argument var slug: String
        @Flag(name: .long) var noChecks: Bool = false
        @Flag(name: .long) var allowUnreviewed: Bool = false
        @Flag(name: .long) var deleteWorktree: Bool = false
        mutating func run() throws {
            let rc = try RunsManager.merge(slug: slug, noChecks: noChecks, allowUnreviewed: allowUnreviewed, deleteWorktree: deleteWorktree)
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct Clean: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "clean")
        @Argument var slug: String
        @Flag(name: .long) var deleteWorktree: Bool = false
        @Flag(name: .long) var force: Bool = false
        mutating func run() throws {
            let rc = try RunsManager.clean(slug: slug, deleteWorktree: deleteWorktree, force: force)
            if rc != 0 { throw ExitCode(rc) }
        }
    }

    struct Prune: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "prune",
            abstract: "Remove historical merged planning files on main and prune old run archives."
        )
        @Flag(name: .long, help: "Preview files that would be removed without deleting them.")
        var dryRun: Bool = false
        @Option(name: .long, help: "Number of recent run archives to keep in planning/run/archive/.")
        var keepArchives: Int = PlanningCleanup.defaultArchiveRetention

        mutating func run() throws {
            let rc = try RunsManager.prune(dryRun: dryRun, keepArchives: keepArchives)
            if rc != 0 { throw ExitCode(rc) }
        }
    }
}

// MARK: - check / clean-run / follow-log / run-plan

struct CheckCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check",
        abstract: "Run harness sync drift check, context size check, build, and tests."
    )

    @Flag(name: .long, help: "Compile tests without executing assertions.")
    var buildOnly: Bool = false

    mutating func run() throws {
        let projectRoot = FileUtilities.resolveRepoRoot()
        let harnessDir = HarnessConfig.findHarnessDir(projectRoot: projectRoot)
        let rc = try CoreCommands.check(projectRoot: projectRoot, harnessDir: harnessDir, buildOnly: buildOnly)
        if rc != 0 { throw ExitCode(rc) }
    }
}

struct CleanRunCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "clean-run",
        abstract: "Archive planning/run/run.log and remove transient run state."
    )

    mutating func run() throws {
        let projectRoot = FileUtilities.resolveRepoRoot()
        let rc = try CoreCommands.cleanRun(projectRoot: projectRoot)
        if rc != 0 { throw ExitCode(rc) }
    }
}

struct FollowLogCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "follow-log",
        abstract: "Follow agent logs live, formatting stream-json and plain-text output.",
        discussion: """
        Omit <log-file> to watch planning/run/logs/ and automatically switch to the
        newest active log file as each phase or task begins. Pass --run <slug> to
        follow a parallel worktree run from the main repository.
        """
    )

    @Argument(help: "Log file or logs directory to follow. Omit to auto-follow planning/run/logs/.")
    var logFile: String?

    @Option(name: .customLong("run"), help: "Follow logs for a specific parallel run slug.")
    var runSlug: String?

    @Flag(name: .long, help: "Format existing contents once and exit instead of following.")
    var once: Bool = false

    @Flag(name: .long, help: "Show full untruncated assistant text and commands.")
    var verbose: Bool = false

    @Flag(name: .long, help: "Force ANSI color output even when piped.")
    var color: Bool = false

    @Flag(name: .long, help: "Disable ANSI color output.")
    var noColor: Bool = false

    mutating func run() throws {
        let colorOverride: Bool? = noColor ? false : (color ? true : nil)
        let fm = FileManager.default

        if let logFile, !logFile.isEmpty {
            let url = URL(fileURLWithPath: logFile)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                let rc = try CoreCommands.followLatestLog(
                    logsDir: url,
                    displayRoot: FileUtilities.resolveRepoRoot(),
                    once: once,
                    color: colorOverride,
                    verbose: verbose
                )
                if rc != 0 { throw ExitCode(rc) }
                return
            }
            let rc = try CoreCommands.followLog(
                logURL: url,
                once: once,
                color: colorOverride,
                verbose: verbose
            )
            if rc != 0 { throw ExitCode(rc) }
            return
        }

        let baseRoot: URL
        if let slug = runSlug, !slug.isEmpty {
            guard let wt = try RunsManager.worktreeURL(forRun: slug) else {
                PlatformUtils.writeStderr("error: no active run named '\(slug)'.\n")
                throw ExitCode(1)
            }
            baseRoot = wt
        } else {
            baseRoot = FileUtilities.resolveRepoRoot()
        }

        let logsDir = baseRoot.appendingPathComponent("planning/run/logs")
        let rc = try CoreCommands.followLatestLog(
            logsDir: logsDir,
            displayRoot: baseRoot,
            once: once,
            color: colorOverride,
            verbose: verbose
        )
        if rc != 0 { throw ExitCode(rc) }
    }
}

struct RunPlanCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run-plan",
        abstract: "Spec-driven automated plan / execute / review / signoff / answer / qa orchestrator."
    )

    @Argument(parsing: .captureForPassthrough)
    var args: [String] = []

    mutating func run() throws {
        let rc = try RunPlanOrchestrator.run(arguments: args)
        if rc != 0 { throw ExitCode(rc) }
    }
}

struct MCPCmd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Run the built-in STDIO MCP server for Designer <-> Planner communication."
    )

    @Option(name: .long, help: "Explicit project repository root (overrides CWD and $HARNESS_DIR/.. fallback).")
    var repo: String?

    mutating func run() throws {
        let explicitRoot: URL? = repo.flatMap { raw -> URL? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded)
        }
        let rc = MCPServer.run(projectRoot: explicitRoot)
        if rc != 0 { throw ExitCode(rc) }
    }
}
