import Foundation

public enum RunPlanOrchestrator {
    private static let usageText = """
    Usage:
      scripts/run-plan.sh [--run <slug>] [--non-interactive] [--brief <path>] [--base <ref>] <command>

      scripts/run-plan.sh plan "<what to plan>"   Planner writes the tasks, then stops for your OK
      scripts/run-plan.sh execute                 Runs every pending task, then the final review
      scripts/run-plan.sh review [--redo|--full]  Runs the final review
      scripts/run-plan.sh signoff [--resume]      (alias: approve) Review Sign-off Brief -> [a] approve or [f] feedback
      scripts/run-plan.sh answer [--all]          Resolves open blocking questions (Spec Arbiter) and wording notes
      scripts/run-plan.sh qa [--resume]           Process a plan's structured QA file
      scripts/run-plan.sh status                  Shows all active parallel runs, slots, tasks, and questions
      scripts/run-plan.sh sync-specs [<slug>|--all] [--force]  Syncs committed docs/spec/ from main into run worktree(s)
      scripts/run-plan.sh merge <slug>            Cleans run planning artifacts, merges auto/<slug> into main, runs checks, releases slot
      scripts/run-plan.sh clean <slug>            Releases a slot (archives logs and deletes branch)
      scripts/run-plan.sh prune [--dry-run]       Removes historical merged planning files on main and prunes old archives
    """

    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Int32 {
        var env = environment
        TTYIO.startCaffeinateIfMacOS(environment: env)

        var repoRoot = FileUtilities.resolveRepoRoot(environment: env)
        env["HARNESS_PROJECT_ROOT"] = repoRoot.path
        _ = FileManager.default.changeCurrentDirectoryPath(repoRoot.path)

        // Parse global options before subcommand.
        var optRun = ""
        var optBrief = ""
        var optBase = ""
        var idx = 0
        while idx < arguments.count {
            let arg = arguments[idx]
            if arg == "--run" {
                guard idx + 1 < arguments.count else { PlatformUtils.writeStderr("error: --run requires a slug\n"); return 1 }
                optRun = arguments[idx + 1]; idx += 2
            } else if arg.hasPrefix("--run=") {
                optRun = String(arg.dropFirst("--run=".count)); idx += 1
            } else if arg == "--non-interactive" {
                env["HARNESS_NON_INTERACTIVE"] = "1"; idx += 1
            } else if arg == "--brief" {
                guard idx + 1 < arguments.count else { PlatformUtils.writeStderr("error: --brief requires a file path\n"); return 1 }
                optBrief = arguments[idx + 1]; idx += 2
            } else if arg.hasPrefix("--brief=") {
                optBrief = String(arg.dropFirst("--brief=".count)); idx += 1
            } else if arg == "--base" {
                guard idx + 1 < arguments.count else { PlatformUtils.writeStderr("error: --base requires a git ref\n"); return 1 }
                optBase = arguments[idx + 1]; idx += 2
            } else if arg.hasPrefix("--base=") {
                optBase = String(arg.dropFirst("--base=".count)); idx += 1
            } else if arg == "--" {
                idx += 1; break
            } else {
                break
            }
        }

        guard idx < arguments.count else {
            print(usageText)
            return 1
        }
        let subcmd = arguments[idx]
        var rest = Array(arguments[(idx + 1)...])

        // Convenience `--run <slug>` after `answer` or `clean`.
        if optRun.isEmpty && (subcmd == "answer" || subcmd == "clean") && !rest.isEmpty {
            if rest[0] == "--run" && rest.count >= 2 {
                optRun = rest[1]
                rest.removeFirst(2)
            } else if rest[0].hasPrefix("--run=") {
                optRun = String(rest[0].dropFirst("--run=".count))
                rest.removeFirst(1)
            }
        }

        // Repo-wide parallel management commands.
        switch subcmd {
        case "status":
            return try RunsManager.status()
        case "sync-specs":
            let force = rest.contains("--force")
            let all = rest.contains("--all")
            let slugArg = rest.first(where: { !$0.hasPrefix("-") }) ?? optRun
            return try RunsManager.syncSpecs(slug: slugArg.isEmpty ? nil : slugArg, all: all || slugArg.isEmpty, force: force)
        case "merge":
            let slug = (!rest.isEmpty && !rest[0].hasPrefix("-")) ? rest.removeFirst() : optRun
            guard !slug.isEmpty else {
                PlatformUtils.writeStderr("Usage: scripts/run-plan.sh merge <slug> [--no-checks] [--allow-unreviewed] [--delete-worktree]\n")
                return 1
            }
            return try RunsManager.merge(
                slug: slug,
                noChecks: rest.contains("--no-checks"),
                allowUnreviewed: rest.contains("--allow-unreviewed"),
                deleteWorktree: rest.contains("--delete-worktree")
            )
        case "clean":
            let slug = (!rest.isEmpty && !rest[0].hasPrefix("-")) ? rest.removeFirst() : optRun
            guard !slug.isEmpty else {
                PlatformUtils.writeStderr("Usage: scripts/run-plan.sh clean <slug> [--delete-worktree] [--force]\n")
                return 1
            }
            return try RunsManager.clean(
                slug: slug,
                deleteWorktree: rest.contains("--delete-worktree"),
                force: rest.contains("--force")
            )
        case "prune":
            let dryRun = rest.contains("--dry-run")
            var keep = PlanningCleanup.defaultArchiveRetention
            if let kIdx = rest.firstIndex(of: "--keep-archives"), kIdx + 1 < rest.count, let parsed = Int(rest[kIdx + 1]) {
                keep = parsed
            } else if let eq = rest.first(where: { $0.hasPrefix("--keep-archives=") }),
                      let parsed = Int(eq.dropFirst("--keep-archives=".count)) {
                keep = parsed
            }
            return try RunsManager.prune(dryRun: dryRun, keepArchives: keep)
        default:
            break
        }

        // Load initial config + automation.env.
        let initialHarnessDir = HarnessConfig.findHarnessDir(projectRoot: repoRoot, environment: env)
        env = AutomationEnvLoader.load(fileURL: repoRoot.appendingPathComponent("scripts/automation.env"), baseEnv: env)
        let initialCfg = try HarnessConfig.loadMerged(projectRoot: repoRoot, harnessDir: initialHarnessDir, environment: env)

        // Handle `answer --all` across all active parallel runs.
        if subcmd == "answer" && rest.first == "--all" {
            let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: repoRoot)
            let slotsURL = commonDir.appendingPathComponent("harness-runs/slots.json")
            let slotsDoc = (try? HarnessConfig.loadJSONObject(at: slotsURL)) ?? [:]
            let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
            var anyRuns = false
            for key in slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
                guard let entry = slots[key],
                      let slug = entry["run"] as? String, !slug.isEmpty,
                      let wtStr = entry["path"] as? String else { continue }
                let branch = (entry["branch"] as? String) ?? "auto/\(slug)"
                anyRuns = true
                print("\n============================================================")
                print("  RUN: \(slug) (slot \(key), \(branch))")
                print("============================================================")
                var subEnv = env
                subEnv["HARNESS_PROJECT_ROOT"] = wtStr
                subEnv["HARNESS_RUN_ID"] = slug
                subEnv["HARNESS_SLOT"] = key
                subEnv["HARNESS_BRANCH"] = branch
                subEnv["HARNESS_RUN_ENTERED"] = "1"
                let rc = try run(arguments: ["answer"], environment: subEnv)
                if rc != 0 { return rc }
            }
            if !anyRuns {
                print("No active parallel runs.")
                _ = mainRoot
            }
            return 0
        }

        // Enter target worktree slot if `--run <slug>` is specified and not already entered.
        if !optRun.isEmpty && env["HARNESS_RUN_ENTERED"] != "1" {
            let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: repoRoot)
            if subcmd == "plan" {
                let dirtySpecs = DesignerBridge.dirtySpecPaths(in: mainRoot)
                if !dirtySpecs.isEmpty {
                    let baseBranch = RunsManager.defaultBaseBranch(mainRoot: mainRoot)
                    PlatformUtils.writeStderr("error: \(DesignerBridgeError.dirtySpecsOnMain(baseBranch: baseBranch, paths: dirtySpecs))\n")
                    return 1
                }
            }
            let rc: Int32
            if subcmd == "plan" {
                rc = try RunsManager.ensureRun(
                    slug: optRun,
                    base: optBase,
                    maxSlots: initialCfg.parallelMaxSlots,
                    worktreeDir: initialCfg.parallelWorktreeDir
                )
            } else {
                rc = try RunsManager.lookupRun(slug: optRun)
            }
            if rc != 0 { return rc }

            // Read assigned slot info directly from slots.json.
            let slotsDoc = try HarnessConfig.loadJSONObject(at: commonDir.appendingPathComponent("harness-runs/slots.json"))
            let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
            guard let found = slots.first(where: { ($0.value["run"] as? String) == optRun }),
                  let wtPath = found.value["path"] as? String else {
                PlatformUtils.writeStderr("error: failed to locate worktree for run '\(optRun)'\n")
                return 1
            }
            let wtURL = URL(fileURLWithPath: wtPath).standardizedFileURL.resolvingSymlinksInPath()
            if subcmd == "plan" || !optBrief.isEmpty {
                do {
                    _ = try DesignerBridge.copyBriefToWorktree(
                        mainRoot: mainRoot,
                        worktree: wtURL,
                        slug: optRun,
                        explicitBrief: optBrief
                    )
                } catch {
                    PlatformUtils.writeStderr("error: \(error)\n")
                    return 1
                }
            }

            let activeSlots = slots.values.filter { ($0["run"] as? String).map { !$0.isEmpty } ?? false }.count
            var nextEnv = env
            nextEnv["HARNESS_PROJECT_ROOT"] = wtURL.path
            nextEnv["HARNESS_RUN_ID"] = optRun
            nextEnv["HARNESS_SLOT"] = found.key
            nextEnv["HARNESS_SLOTS"] = String(max(1, activeSlots))
            nextEnv["HARNESS_WORKTREE"] = wtURL.path
            nextEnv["HARNESS_BRANCH"] = (found.value["branch"] as? String) ?? "auto/\(optRun)"
            nextEnv["HARNESS_RUN_ENTERED"] = "1"
            return try run(arguments: [subcmd] + rest, environment: nextEnv)
        }

        // Auto-detect if invoked directly inside a slot worktree.
        if (env["HARNESS_RUN_ID"] ?? "").isEmpty {
            if let (_, commonDir) = try? RunsManager.getRepoTopology(startDir: repoRoot),
               let slotsDoc = try? HarnessConfig.loadJSONObject(at: commonDir.appendingPathComponent("harness-runs/slots.json")),
               let slots = slotsDoc["slots"] as? [String: [String: Any]] {
                let activeSlots = slots.values.filter { ($0["run"] as? String).map { !$0.isEmpty } ?? false }.count
                for (key, entry) in slots {
                    guard let slug = entry["run"] as? String, !slug.isEmpty,
                          let wtStr = entry["path"] as? String else { continue }
                    let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
                    if repoRoot.path == wt.path || repoRoot.path.hasPrefix(wt.path + "/") {
                        env["HARNESS_RUN_ID"] = slug
                        env["HARNESS_SLOT"] = key
                        env["HARNESS_SLOTS"] = String(max(1, activeSlots))
                        env["HARNESS_WORKTREE"] = wt.path
                        env["HARNESS_BRANCH"] = (entry["branch"] as? String) ?? "auto/\(slug)"
                        repoRoot = wt
                        env["HARNESS_PROJECT_ROOT"] = wt.path
                        _ = FileManager.default.changeCurrentDirectoryPath(wt.path)
                        break
                    }
                }
            }
        }

        let autoEnvURL = repoRoot.appendingPathComponent("scripts/automation.env")
        guard FileManager.default.fileExists(atPath: autoEnvURL.path) else {
            PlatformUtils.writeStderr("error: missing scripts/automation.env\n")
            return 1
        }
        env = AutomationEnvLoader.load(fileURL: autoEnvURL, baseEnv: env)
        let harnessDir = HarnessConfig.findHarnessDir(projectRoot: repoRoot, environment: env)
        let cfg = try HarnessConfig.loadMerged(projectRoot: repoRoot, harnessDir: harnessDir, environment: env)

        let session = try RunPlanSession(repoRoot: repoRoot, harnessDir: harnessDir, config: cfg, env: env)
        defer { session.cleanupOnExit() }

        do {
            try session.applySlotEnv()
            switch subcmd {
            case "plan":
                let topic = rest.joined(separator: " ")
                try cmdPlan(session: session, topic: topic)
            case "execute":
                try cmdExecute(session: session)
            case "review":
                try cmdReview(session: session, mode: rest.first ?? "")
            case "signoff", "approve":
                if rest.first == "--resume" {
                    try cmdSignoffResume(session: session)
                } else {
                    try cmdSignoff(session: session)
                }
            case "qa":
                if rest.first == "--resume" {
                    try cmdQAResume(session: session)
                } else {
                    try cmdQA(session: session)
                }
            case "answer":
                try cmdAnswer(session: session)
            default:
                print(usageText)
                return 1
            }
            return 0
        } catch let stop as RunPlanStopError {
            return stop.code
        }
    }

    // MARK: - plan

    private static func cmdPlan(session: RunPlanSession, topic: String) throws {
        guard !topic.isEmpty else {
            print("Usage: \(session.runCmdPrefix) plan \"<what to plan>\"")
            throw RunPlanStopError(1)
        }
        try session.ensureBranch()
        session.updateRunState(stage: "planning")
        if !session.runID.isEmpty {
            let fm = FileManager.default
            try fm.createDirectory(at: session.repoRoot.appendingPathComponent("planning/plans"), withIntermediateDirectories: true)
            try fm.createDirectory(at: session.repoRoot.appendingPathComponent("planning/questions"), withIntermediateDirectories: true)
            try fm.createDirectory(at: session.repoRoot.appendingPathComponent("planning/feedback"), withIntermediateDirectories: true)
            session.ensureQuestionsFile()
        }

        let q = session.questionsSum()
        let beforeHeadings = session.blockingQuestionHeadings()
        let briefNote = FileManager.default.fileExists(atPath: session.designBrief.path) ? " Read phase design brief: planning/run/design-brief.md." : ""
        let runScopeNote: String
        if !session.runID.isEmpty {
            runScopeNote = " Parallel run scope: \(session.runID). Write the plan to \(session.planFileRel) (do not edit planning/PLAN.md). Name task files \(session.runID)-01-<slug>.md, \(session.runID)-02-<slug>.md, ... (next free \(session.runID)-NN in planning/tasks/pending/ and planning/tasks/done/) with headings '# \(session.runID)-NN — <Title>' and scoped Depends on IDs. Log any open questions in \(session.questionsRel) (do not edit planning/QUESTIONS.md)."
        } else {
            runScopeNote = ""
        }

        session.log("Planning (\(session.plannerRunner)/\(session.plannerModel)): \(topic)")
        let planLog = session.runDir.appendingPathComponent("logs/plan.log")
        let ok = AgentRunner.runHeadless(
            role: "planner",
            runner: session.plannerRunner,
            model: session.plannerModel,
            logURL: planLog,
            prompt: "Act as the Planner (AGENTS.md, \(session.automationDoc) section Planner\(session.stackAutoNote)).\(briefNote)\(runScopeNote) Plan: \(topic)",
            tools: session.plannerTools,
            settingsFile: session.claudeAutoSettings,
            cwd: session.repoRoot,
            env: session.env
        )
        if !ok {
            try session.die("Planner failed (\(session.plannerRunner) error or usage limit). See planning/run/logs/plan.log")
        }
        let (pathsOK, _) = try session.verifyChangedPaths(role: "planner_reviewer")
        if !pathsOK {
            try session.die("Planner modified files outside planning/. Inspect git status.")
        }
        _ = try ProcessRunner.git(["add", "-A"], cwd: session.repoRoot, check: true)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "Add plan: \(topic)"], cwd: session.repoRoot, check: true)

        if session.questionsSum() != q {
            let (tStatus, _) = try session.triageQuestions(ctxTag: "plan-r\(session.planRetries)", beforeHeadings: beforeHeadings, taskRel: "")
            switch tStatus {
            case .resolved, .answered:
                if session.planRetries < 1 {
                    session.planRetries += 1
                    session.log("Plan questions resolved; re-running Planner with updated specs")
                    try cmdPlan(session: session, topic: topic)
                    return
                }
                session.updateRunState(stage: "planned")
                session.notify(title: "Plan questions resolved", message: "Specs updated. Review \(session.planFileRel) or re-run: \(session.runCmdPrefix) plan \"\(topic)\"")
                return
            default:
                session.updateRunState(stage: "blocked")
                session.notify(title: "Plan has questions", message: "Run: \(session.runCmdPrefix) answer, then re-run: \(session.runCmdPrefix) plan \"\(topic)\"")
                return
            }
        }

        var missingSpikeQA: [String] = []
        var badDeferred: [String] = []
        let pendingFiles = session.listPendingTasks()
        for sf in pendingFiles {
            if session.isSpikeTask(sf) {
                let sq = session.spikeQAFile(sf)
                if sq.isEmpty || !FileManager.default.fileExists(atPath: session.repoRoot.appendingPathComponent(sq).path) {
                    missingSpikeQA.append(session.taskID(for: sf))
                }
            }
            if let did = session.deferredTesterID(sf) {
                let match = pendingFiles.first { $0.lastPathComponent.hasPrefix("\(did)-") }
                let hasTesterRole = match.flatMap { try? String(contentsOf: $0, encoding: .utf8) }?
                    .components(separatedBy: "\n").contains(where: { $0.hasPrefix("Role: Tester") }) ?? false
                if !hasTesterRole {
                    badDeferred.append("\(session.taskID(for: sf))->\(did)")
                }
            }
        }

        session.updateRunState(stage: "planned")
        if !missingSpikeQA.isEmpty {
            session.notify(title: "Plan incomplete", message: "Spike task(s) \(missingSpikeQA.joined(separator: " ")) have no existing spike verification file. Add it (\(session.qaFormatDoc)), then run: \(session.runCmdPrefix) execute")
        } else if !badDeferred.isEmpty {
            session.notify(title: "Plan incomplete", message: "Deferred-test task(s) \(badDeferred.joined(separator: " ")) do not point to a pending Tester task. Fix the plan, then run: \(session.runCmdPrefix) execute")
        } else {
            session.notify(title: "Plan ready", message: "Review \(session.planFileRel) and planning/tasks/pending/ for approval, then run: \(session.runCmdPrefix) execute\(session.wordingNote())")
        }
    }

    // MARK: - execute

    private static func cmdExecute(session: RunPlanSession) throws {
        try session.ensureBranch()
        session.updateRunState(stage: "executing")
        try "".write(to: session.statusFile, atomically: true, encoding: .utf8)

        while let f = session.nextTask() {
            let id = session.taskID(for: f)
            let isSpike = session.isSpikeTask(f)
            let spikeQA = isSpike ? session.spikeQAFile(f) : ""
            try session.runTask(f)
            if isSpike && session.isDone(taskID: id) {
                session.log("Spike gate: task \(id) done; stopping execute before dependent tasks")
                session.updateRunState(stage: "spike-gate", task: id)
                if !spikeQA.isEmpty {
                    session.notify(title: "Spike ready", message: "Task \(id) committed. Test on \(session.qaTarget) using \(spikeQA), then run: \(session.runCmdPrefix) execute")
                } else {
                    session.notify(title: "Spike ready", message: "Task \(id) committed. Test the spike on \(session.qaTarget), then run: \(session.runCmdPrefix) execute")
                }
                return
            }
        }

        let left = session.listPendingTasks().count
        if left == 0 {
            try cmdReview(session: session, mode: "")
        } else {
            let blockedIDs = session.listStatus("blocked")
            let failedIDs = session.listStatus("failed")
            var summary = "\(left) pending task(s) left."
            if !blockedIDs.isEmpty { summary += " Blocked: \(blockedIDs.joined(separator: " "))." }
            if !failedIDs.isEmpty { summary += " Failed: \(failedIDs.joined(separator: " "))." }
            let nextHint: String
            if !blockedIDs.isEmpty {
                nextHint = "run: \(session.runCmdPrefix) answer, then \(session.runCmdPrefix) execute"
                session.updateRunState(stage: "blocked")
            } else {
                nextHint = "run: \(session.runCmdPrefix) execute"
                session.updateRunState(stage: "failed")
            }
            session.notify(title: "Tasks skipped", message: "\(summary) Check \(session.questionsRel) and planning/run/run.log, then \(nextHint)")
        }
    }

    // MARK: - review

    private static func cmdReview(session: RunPlanSession, mode: String) throws {
        guard mode.isEmpty || mode == "--redo" || mode == "--full" else {
            print("Usage: \(session.runCmdPrefix) review [--redo|--full]")
            throw RunPlanStopError(1)
        }
        try session.ensureBranch()
        session.updateRunState(stage: "reviewing")

        let curRound = Int((try? String(contentsOf: session.runDir.appendingPathComponent("review-round"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0") ?? 0
        let qround = session.qaRound()
        guard let bf = session.baseFile else { try session.die("Missing base file") }

        let bfRev = URL(fileURLWithPath: bf.path + ".review")
        let bfRevFile = URL(fileURLWithPath: bf.path + ".review-file")
        let bfRevPrev = URL(fileURLWithPath: bf.path + ".review.prev")
        let bfRevFilePrev = URL(fileURLWithPath: bf.path + ".review-file.prev")

        var prevBase = (try? String(contentsOf: bfRev, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var prevFile = (try? String(contentsOf: bfRevFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let round: Int
        switch mode {
        case "--redo":
            round = max(1, curRound)
            prevBase = (try? String(contentsOf: bfRevPrev, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            prevFile = (try? String(contentsOf: bfRevFilePrev, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        case "--full":
            round = 1
            prevBase = ""
            prevFile = ""
        default:
            round = curRound + 1
        }

        let tag: String
        if mode == "--full" {
            tag = qround > 0 ? "qa\(qround)-full" : "full"
        } else {
            tag = qround > 0 ? "qa\(qround)-\(round)" : "\(round)"
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        let dateStr = df.string(from: Date())
        let outRel = session.runID.isEmpty
            ? "planning/reviews/\(dateStr)-auto-review-\(tag).md"
            : "planning/reviews/\(dateStr)-\(session.runID)-review-\(tag).md"
        let outURL = session.repoRoot.appendingPathComponent(outRel)
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var reviewBase = (try String(contentsOf: bf, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)
        var scope = "Base commit: \(reviewBase)."
        if mode != "--full" && (round > 1 || qround > 0) && !prevBase.isEmpty {
            reviewBase = prevBase
            scope = "Fix round (\(session.automationDoc), Reviewer, Fix rounds). Base commit: \(prevBase). Previous review: \(prevFile)."
        }

        // Conditional review preflight
        if !session.config.reviewPreflight.isEmpty {
            var runPreflight = true
            let verifs = session.config.reviewPreflightWhenVerification
            if !verifs.isEmpty && !session.rangeHasVerification(reviewBase: reviewBase, kinds: verifs) {
                runPreflight = false
                session.log("Review round \(tag): skipping review preflight (no tasks matching: \(verifs.joined(separator: " ")))")
            }
            if runPreflight {
                let pfRes = try ProcessRunner.runShell(session.config.reviewPreflight, cwd: session.repoRoot, environment: session.env, passthrough: true)
                if !pfRes.succeeded {
                    try session.die("Review preflight failed. Fix the requirement above, then run: \(session.runCmdPrefix) review")
                }
            }
        }

        session.log("Review round \(tag)" + (mode.isEmpty ? "" : " (\(mode))"))

        // Scripted check.sh
        let checkLog = session.runDir.appendingPathComponent("logs/review-check-\(tag).log")
        let checkLogRel = FileUtilities.relativePath(from: session.repoRoot, to: checkLog)
        let chkRes = try ProcessRunner.run(executable: session.repoRoot.appendingPathComponent("scripts/check.sh").path, cwd: session.repoRoot, environment: session.env)
        try (chkRes.stdout + chkRes.stderr).write(to: checkLog, atomically: true, encoding: .utf8)
        if !chkRes.succeeded {
            try session.die("scripts/check.sh failed before review \(tag). See \(checkLogRel)")
        }

        // Optional UI tests
        var uiTestNote = ""
        let uiScript = session.repoRoot.appendingPathComponent("scripts/ui-test.sh")
        if FileManager.default.fileExists(atPath: uiScript.path) && PlatformUtils.isExecutable(uiScript) {
            session.refreshSlotEnv()
            let uiLog = session.runDir.appendingPathComponent("logs/review-ui-test-\(tag).log")
            let uiLogRel = FileUtilities.relativePath(from: session.repoRoot, to: uiLog)
            let supportsChanged = ((try? String(contentsOf: uiScript, encoding: .utf8)) ?? "").contains("--changed")

            if mode != "--full" && supportsChanged {
                session.log("Review round \(tag): running scoped UI tests (scripts/ui-test.sh --changed \(reviewBase))")
                let uiRes = try ProcessRunner.run(executable: uiScript.path, arguments: ["--changed", reviewBase], cwd: session.repoRoot, environment: session.env)
                try (uiRes.stdout + uiRes.stderr).write(to: uiLog, atomically: true, encoding: .utf8)
                if uiRes.succeeded {
                    if session.uiTestsSkipped(logURL: uiLog) {
                        session.log("Review round \(tag): scoped UI tests skipped (no UI suites affected since \(reviewBase))")
                        uiTestNote = " UI tests log: \(uiLogRel) (skipped — scoped --changed \(reviewBase) found no affected UI suites; run \(session.runCmdPrefix) review --full for the full regression gate)."
                    } else {
                        session.log("Review round \(tag): scoped UI tests passed")
                        uiTestNote = " UI tests log: \(uiLogRel) (passed, scoped --changed \(reviewBase))."
                    }
                } else {
                    session.log("Review round \(tag): scoped UI tests failed (see \(uiLogRel)); passing failure log to Reviewer")
                    uiTestNote = " UI tests log: \(uiLogRel) (FAILED, scoped --changed \(reviewBase) — inspect every failure, diagnose app vs test bug, and issue VERDICT: fix or VERDICT: needs-developer)."
                }
            } else {
                session.log("Review round \(tag): running full UI tests (scripts/ui-test.sh)")
                let uiRes = try ProcessRunner.run(executable: uiScript.path, cwd: session.repoRoot, environment: session.env)
                try (uiRes.stdout + uiRes.stderr).write(to: uiLog, atomically: true, encoding: .utf8)
                if uiRes.succeeded {
                    session.log("Review round \(tag): full UI tests passed")
                    uiTestNote = " UI tests log: \(uiLogRel) (passed, full suite)."
                } else {
                    session.log("Review round \(tag): full UI tests failed (see \(uiLogRel)); passing failure log to Reviewer")
                    uiTestNote = " UI tests log: \(uiLogRel) (FAILED, full suite — inspect every failure, diagnose app vs test bug, and issue VERDICT: fix or VERDICT: needs-developer)."
                }
            }
        }

        let lastNote = round > session.maxReviewRounds ? " This is the last review round." : ""
        let q = session.questionsSum()
        let beforeHeadings = session.blockingQuestionHeadings()
        let qf = session.qaFileRel()
        let qaNote = qf.isEmpty ? "" : " QA file: \(qf)."
        let runReviewNote = session.runID.isEmpty ? "" : " Plan file: \(session.planFileRel). Questions file: \(session.questionsRel). Name any fix tasks \(session.runID)-NN-<slug>.md."

        var reviewCtxNote = ""
        if !session.config.reviewContextScript.isEmpty {
            let ctxScript = session.repoRoot.appendingPathComponent(session.config.reviewContextScript)
            if FileManager.default.fileExists(atPath: ctxScript.path),
               let res = try? ProcessRunner.run(executable: "/bin/sh", arguments: [ctxScript.path], cwd: session.repoRoot, environment: session.env) {
                let txt = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !txt.isEmpty { reviewCtxNote = " \(txt)" }
            }
        }

        var needReviewLock = false
        if !session.config.reviewLockWhenVerification.isEmpty && session.rangeHasVerification(reviewBase: reviewBase, kinds: session.config.reviewLockWhenVerification) {
            needReviewLock = true
            session.log("Review round \(tag): acquiring exclusive review lock")
            try session.acquireStageLock("review")
        }

        session.log("Review round \(tag) (\(session.reviewerRunner)/\(session.reviewerModel))")
        let revLog = session.runDir.appendingPathComponent("logs/review-\(tag).log")
        let revOK = AgentRunner.runHeadless(
            role: "reviewer",
            runner: session.reviewerRunner,
            model: session.reviewerModel,
            logURL: revLog,
            prompt: "Act as the Reviewer (\(session.automationDoc), Reviewer\(session.stackAutoNote)). \(scope) Review tag: \(tag). Checks log: \(checkLogRel) (passed).\(uiTestNote)\(qaNote)\(runReviewNote)\(reviewCtxNote) Write the review to \(outRel).\(lastNote)",
            tools: session.reviewerTools,
            settingsFile: session.claudeAutoSettings,
            cwd: session.repoRoot,
            env: session.env
        )
        if needReviewLock { session.releaseStageLock() }
        if !revOK {
            try session.die("Reviewer failed (\(session.reviewerRunner) error or usage limit). See planning/run/logs/review-\(tag).log")
        }

        let (pathsOK, _) = try session.verifyChangedPaths(role: "planner_reviewer")
        if !pathsOK {
            try session.die("Reviewer modified files outside planning/. Inspect git status.")
        }

        var verdict = ""
        if let firstLine = ((try? String(contentsOf: outURL, encoding: .utf8)) ?? "").components(separatedBy: "\n").first {
            let vRegex = try! NSRegularExpression(pattern: #"^VERDICT:[ \t]*(.*)$"#)
            let ns = firstLine as NSString
            if let m = vRegex.firstMatch(in: firstLine, range: NSRange(location: 0, length: ns.length)) {
                verdict = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        _ = try ProcessRunner.git(["add", "-A"], cwd: session.repoRoot, check: true)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "Add automated review \(tag)"], cwd: session.repoRoot, check: true)

        try "\(round)\n".write(to: session.runDir.appendingPathComponent("review-round"), atomically: true, encoding: .utf8)
        if !prevBase.isEmpty {
            try "\(prevBase)\n".write(to: bfRevPrev, atomically: true, encoding: .utf8)
            try "\(prevFile)\n".write(to: bfRevFilePrev, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: bfRevPrev)
            try? FileManager.default.removeItem(at: bfRevFilePrev)
        }
        let headSha = try ProcessRunner.git(["rev-parse", "HEAD"], cwd: session.repoRoot, check: true).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try "\(headSha)\n".write(to: bfRev, atomically: true, encoding: .utf8)
        try "\(outRel)\n".write(to: bfRevFile, atomically: true, encoding: .utf8)

        switch verdict {
        case "pass":
            session.updateRunState(stage: "ready-for-signoff")
            if !qf.isEmpty && FileManager.default.fileExists(atPath: session.repoRoot.appendingPathComponent(qf).path) {
                session.notify(title: "Ready for sign-off", message: "Code review passed (\(outRel)). Smoke-test on \(session.qaTarget) (or run \(qf)), then run: \(session.runCmdPrefix) signoff (or qa)\(session.wordingNote())")
            } else {
                session.notify(title: "Ready for sign-off", message: "Code review passed (\(outRel)). Smoke-test on \(session.qaTarget), then run: \(session.runCmdPrefix) signoff\(session.wordingNote())")
            }
        case "fix":
            if round <= session.maxReviewRounds {
                session.log("Review asked for fixes")
                try cmdExecute(session: session)
            } else {
                session.updateRunState(stage: "failed")
                session.notify(title: "Review failed", message: "Findings remain after \(session.maxReviewRounds) fix round(s). Read \(outRel), resolve, then run: \(session.runCmdPrefix) execute")
            }
        default:
            session.updateRunState(stage: "blocked")
            if session.questionsSum() != q {
                let (tStatus, _) = try session.triageQuestions(ctxTag: "review-\(tag)", beforeHeadings: beforeHeadings, taskRel: "")
                if tStatus == .resolved || tStatus == .answered {
                    session.notify(title: "Review questions resolved", message: "Specs updated (\(outRel)). Run: \(session.runCmdPrefix) review --redo (or execute)")
                } else {
                    session.notify(title: "Review needs decision", message: "Read \(outRel). Run: \(session.runCmdPrefix) answer, then \(session.runCmdPrefix) execute (or review --redo)")
                }
            } else {
                session.notify(title: "Review needs decision", message: "Read \(outRel) and \(session.questionsRel), resolve, then run: \(session.runCmdPrefix) execute (or review --redo)")
            }
        }
    }

    // MARK: - signoff / signoff --resume

    private static func latestReviewFile(session: RunPlanSession) -> String {
        if let bf = session.baseFile,
           let rf = (try? String(contentsOf: URL(fileURLWithPath: bf.path + ".review-file"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rf.isEmpty,
           FileManager.default.fileExists(atPath: session.repoRoot.appendingPathComponent(rf).path) {
            return rf
        }
        let revDir = session.repoRoot.appendingPathComponent("planning/reviews")
        guard let items = try? FileManager.default.contentsOfDirectory(at: revDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return ""
        }
        let filtered = items.filter { url in
            let n = url.lastPathComponent
            guard n.hasSuffix(".md") else { return false }
            if !session.runID.isEmpty { return n.contains("-\(session.runID)-review-") }
            return true
        }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        return filtered.first.map { FileUtilities.relativePath(from: session.repoRoot, to: $0) } ?? ""
    }

    private static func cmdSignoff(session: RunPlanSession) throws {
        let branch = try ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: session.repoRoot, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard branch.hasPrefix("auto/") else {
            try session.die("Not on an auto/* branch (currently on \(branch)).")
        }
        session.baseFile = session.runDir.appendingPathComponent("base-\(branch.replacingOccurrences(of: "/", with: "-"))")
        let revFile = latestReviewFile(session: session)

        guard TTYIO.hasTTY(environment: session.env) else {
            try session.die("\(session.runCmdPrefix) signoff requires an interactive terminal (/dev/tty).")
        }

        TTYIO.printTTY("\n============================================================\n  HUMAN SIGN-OFF (\(branch))\n============================================================\n")
        if !revFile.isEmpty {
            let revText = (try? String(contentsOf: session.repoRoot.appendingPathComponent(revFile), encoding: .utf8)) ?? ""
            var revVerdict = "unknown"
            if let first = revText.components(separatedBy: "\n").first, first.hasPrefix("VERDICT:") {
                revVerdict = String(first.dropFirst("VERDICT:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            TTYIO.printTTY("Latest review: \(revFile) (VERDICT: \(revVerdict))\n\n")
            if let brief = Arbiter.parseMarkdownH2(revText).first(where: { $0.heading.lowercased() == "sign-off brief" })?.body, !brief.isEmpty {
                TTYIO.printTTY("\(brief)\n\n")
            } else {
                TTYIO.printTTY("(No \"## Sign-off Brief\" section in \(revFile) — inspect the review file directly.)\n\n")
            }
        } else {
            TTYIO.printTTY("Warning: no automated review file found yet. Consider running: \(session.runCmdPrefix) review\n\n")
        }

        let wc = session.wordingQuestionsCount()
        if wc > 0 { TTYIO.printTTY("Open wording-only spec notes: \(wc) (in \(session.questionsRel))\n") }
        let fbDirty = (try? ProcessRunner.git(["status", "--porcelain", "--", session.feedbackRel], cwd: session.repoRoot, check: false))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if FileManager.default.fileExists(atPath: session.feedbackURL.path) && fbDirty {
            TTYIO.printTTY("Detected uncommitted notes in \(session.feedbackRel) (press [f] to submit them).\n")
        }
        TTYIO.printTTY("\n")

        while true {
            let ans = TTYIO.readLineTTY(prompt: "  [a] approve & finish (ready to merge)   [f] request changes (feedback)   [q] quit\n> ") ?? "q"
            switch ans.lowercased() {
            case "a":
                let dirty = try ProcessRunner.git(["status", "--porcelain"], cwd: session.repoRoot, check: true).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if !dirty.isEmpty {
                    TTYIO.printTTY("Working tree has uncommitted changes. Commit or stash them before approving.\n")
                    continue
                }
                let wcNow = session.wordingQuestionsCount()
                if wcNow > 0 {
                    let swAns = TTYIO.readLineTTY(prompt: "Apply \(wcNow) wording-only spec note(s) now before finishing? [y/N]: ") ?? "n"
                    if swAns.lowercased() == "y" { try cmdAnswer(session: session) }
                }
                session.log("Sign-off approved on \(branch)")
                session.updateRunState(stage: "approved")
                if !session.runID.isEmpty {
                    session.notify(title: "Ready to merge", message: "Sign-off approved on \(branch). Next: scripts/run-plan.sh merge \(session.runID)")
                } else {
                    session.notify(title: "Ready to merge", message: "Sign-off approved on \(branch). Next: git checkout main && git merge \(branch) && scripts/clean-run.sh")
                }
                return

            case "f":
                let fround = session.qaRound() + 1
                try FileManager.default.createDirectory(at: session.feedbackURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let curFbDirty = (try? ProcessRunner.git(["status", "--porcelain", "--", session.feedbackRel], cwd: session.repoRoot, check: false))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                if FileManager.default.fileExists(atPath: session.feedbackURL.path) && curFbDirty {
                    TTYIO.printTTY("Using uncommitted feedback from \(session.feedbackRel).\n")
                } else {
                    TTYIO.printTTY("\nEnter feedback items (one bullet per line; empty line to finish, or \"c\" to cancel):\n")
                    var bullets: [String] = []
                    while let line = TTYIO.readLineTTY(prompt: "  - ") {
                        if line.isEmpty { break }
                        if bullets.isEmpty && line.lowercased() == "c" {
                            bullets = []
                            break
                        }
                        bullets.append("- \(line)")
                    }
                    if bullets.isEmpty {
                        TTYIO.printTTY("No feedback entered.\n")
                        continue
                    }
                    var existing = (try? String(contentsOf: session.feedbackURL, encoding: .utf8)) ?? "# Sign-off Feedback\n"
                    let df = DateFormatter()
                    df.dateFormat = "yyyy-MM-dd"
                    existing += "\n## Feedback, round \(fround) (\(df.string(from: Date())))\n\n" + bullets.joined(separator: "\n") + "\n"
                    try existing.write(to: session.feedbackURL, atomically: true, encoding: .utf8)
                }
                let fbSt = try ProcessRunner.git(["status", "--porcelain", "--", session.feedbackRel], cwd: session.repoRoot, check: false)
                if !fbSt.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    _ = try ProcessRunner.git(["add", "--", session.feedbackRel], cwd: session.repoRoot, check: true)
                    _ = try ProcessRunner.git(["commit", "-q", "-m", "Record sign-off feedback round \(fround)", "--", session.feedbackRel], cwd: session.repoRoot, check: true)
                }

                try session.ensureBranch()
                let q = session.questionsSum()
                let beforeHeadings = session.blockingQuestionHeadings()
                let fbScopeNote = session.runID.isEmpty ? "" : " Plan file: \(session.planFileRel). Questions file: \(session.questionsRel). Name fix tasks \(session.runID)-NN-<slug>.md."

                session.log("Sign-off feedback round \(fround) (\(session.plannerRunner)/\(session.plannerModel))")
                let ok = AgentRunner.runHeadless(
                    role: "planner",
                    runner: session.plannerRunner,
                    model: session.plannerModel,
                    logURL: session.runDir.appendingPathComponent("logs/signoff-\(fround).log"),
                    prompt: "Act as the Planner (AGENTS.md, \(session.automationDoc) section Planner, Sign-off feedback\(session.stackAutoNote)). Feedback file: \(session.feedbackRel).\(fbScopeNote) Process feedback round \(fround).",
                    tools: session.plannerTools,
                    settingsFile: session.claudeAutoSettings,
                    cwd: session.repoRoot,
                    env: session.env
                )
                if !ok {
                    try session.die("Planner failed on sign-off feedback (\(session.plannerRunner) error or usage limit). See planning/run/logs/signoff-\(fround).log")
                }
                let (pathsOK, _) = try session.verifyChangedPaths(role: "planner_reviewer")
                if !pathsOK { try session.die("Planner modified files outside planning/. Inspect git status.") }

                _ = try ProcessRunner.git(["add", "-A"], cwd: session.repoRoot, check: true)
                _ = try ProcessRunner.git(["commit", "-q", "-m", "Add fix tasks after sign-off feedback round \(fround)"], cwd: session.repoRoot, check: true)
                try "\(fround)\n".write(to: session.runDir.appendingPathComponent("qa-round"), atomically: true, encoding: .utf8)
                try "0\n".write(to: session.runDir.appendingPathComponent("review-round"), atomically: true, encoding: .utf8)

                if session.questionsSum() != q {
                    let (tStatus, _) = try session.triageQuestions(ctxTag: "signoff-\(fround)", beforeHeadings: beforeHeadings, taskRel: "")
                    if tStatus == .resolved || tStatus == .answered {
                        if session.signoffAutoResumed < 1 {
                            session.signoffAutoResumed += 1
                            session.log("Sign-off round \(fround) questions resolved; resuming feedback planning")
                            try cmdSignoffResume(session: session)
                            return
                        }
                        session.notify(title: "Feedback questions resolved", message: "Sign-off round \(fround): specs updated. Run: \(session.runCmdPrefix) signoff --resume")
                    } else {
                        session.notify(title: "Feedback has questions", message: "Sign-off round \(fround): run \(session.runCmdPrefix) answer, then \(session.runCmdPrefix) signoff --resume")
                    }
                } else {
                    session.notify(title: "Fix tasks ready", message: "Sign-off round \(fround): review \(session.planFileRel) (Feedback Coverage) and planning/tasks/pending/ for approval, then run: \(session.runCmdPrefix) execute")
                }
                return

            case "q":
                session.log("Sign-off deferred by developer")
                return
            default:
                continue
            }
        }
    }

    private static func cmdSignoffResume(session: RunPlanSession) throws {
        guard FileManager.default.fileExists(atPath: session.feedbackURL.path) else {
            try session.die("Missing \(session.feedbackRel). Run: \(session.runCmdPrefix) signoff")
        }
        let fround = session.qaRound()
        guard fround > 0 else { try session.die("No feedback round to resume. Run: \(session.runCmdPrefix) signoff") }
        try session.ensureBranch()
        let q = session.questionsSum()
        let beforeHeadings = session.blockingQuestionHeadings()
        let fbScopeNote = session.runID.isEmpty ? "" : " Plan file: \(session.planFileRel). Questions file: \(session.questionsRel). Name fix tasks \(session.runID)-NN-<slug>.md."

        session.log("Sign-off feedback round \(fround) resumed (\(session.plannerRunner)/\(session.plannerModel))")
        let ok = AgentRunner.runHeadless(
            role: "planner",
            runner: session.plannerRunner,
            model: session.plannerModel,
            logURL: session.runDir.appendingPathComponent("logs/signoff-\(fround)-resume.log"),
            prompt: "Act as the Planner (AGENTS.md, \(session.automationDoc) section Planner, Sign-off feedback, Resume\(session.stackAutoNote)). Feedback file: \(session.feedbackRel).\(fbScopeNote) Resume feedback round \(fround).",
            tools: session.plannerTools,
            settingsFile: session.claudeAutoSettings,
            cwd: session.repoRoot,
            env: session.env
        )
        if !ok {
            try session.die("Planner failed on sign-off resume (\(session.plannerRunner) error or usage limit). See planning/run/logs/signoff-\(fround)-resume.log")
        }
        let (pathsOK, _) = try session.verifyChangedPaths(role: "planner_reviewer")
        if !pathsOK { try session.die("Planner modified files outside planning/. Inspect git status.") }
        _ = try ProcessRunner.git(["add", "-A"], cwd: session.repoRoot, check: true)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "Add fix tasks after answers to sign-off round \(fround)"], cwd: session.repoRoot, check: true)

        if session.questionsSum() != q {
            let (tStatus, _) = try session.triageQuestions(ctxTag: "signoff-\(fround)-resume", beforeHeadings: beforeHeadings, taskRel: "")
            if tStatus == .resolved || tStatus == .answered {
                session.notify(title: "Feedback questions resolved", message: "Sign-off round \(fround): specs updated. Run: \(session.runCmdPrefix) signoff --resume")
            } else {
                session.notify(title: "Feedback has questions", message: "Sign-off round \(fround): run \(session.runCmdPrefix) answer, then \(session.runCmdPrefix) signoff --resume")
            }
        } else {
            session.notify(title: "Fix tasks ready", message: "Sign-off round \(fround): review \(session.planFileRel) (Feedback Coverage) and planning/tasks/pending/ for approval, then run: \(session.runCmdPrefix) execute")
        }
    }

    // MARK: - qa / qa --resume

    private static func cmdQA(session: RunPlanSession) throws {
        let fileRel = session.qaFileRel()
        let fileURL = session.repoRoot.appendingPathComponent(fileRel)
        guard !fileRel.isEmpty && FileManager.default.fileExists(atPath: fileURL.path) else {
            try session.die("\(session.planFileRel) names no QA file that exists (line 'QA: planning/qa/...').")
        }
        let qaText = try String(contentsOf: fileURL, encoding: .utf8)
        let supRegex = try! NSRegularExpression(pattern: #"(?mi)^Status:[ \t]*superseded.*$"#)
        if let m = supRegex.firstMatch(in: qaText, range: NSRange(qaText.startIndex..., in: qaText)),
           let r = Range(m.range, in: qaText) {
            try session.die("\(fileRel) is superseded (\(qaText[r])). Update the 'QA:' line in \(session.planFileRel) to the active QA file.")
        }

        let st = try ProcessRunner.git(["status", "--porcelain", "--", fileRel], cwd: session.repoRoot, check: false)
        if !st.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try ProcessRunner.git(["add", "--", fileRel], cwd: session.repoRoot, check: true)
            _ = try ProcessRunner.git(["commit", "-q", "-m", "Record QA results: \(fileRel)", "--", fileRel], cwd: session.repoRoot, check: true)
        }
        try session.ensureBranch()

        let rows = QAResults.activeRows(qaText)
        guard !rows.isEmpty else { try session.die("No Results table found in \(fileRel).") }

        let open = rows.filter { $0.result.isEmpty }.map(\.number)
        let validValues: Set<String> = ["pass", "fail", "accepted", "n/a"]
        let bad = rows.filter { !$0.result.isEmpty && !validValues.contains($0.result) }.map(\.number)
        if !open.isEmpty { try session.die("QA incomplete: use case(s) \(open.joined(separator: " "))  have no result in the active Results table(s) of \(fileRel).") }
        if !bad.isEmpty { try session.die("Use case(s) \(bad.joined(separator: " "))  in \(fileRel): write Pass, Fail, Accepted or N/A.") }

        let fails = rows.filter { $0.result == "fail" }.map(\.number)
        let comments = rows.filter { ($0.result == "pass" || $0.result == "n/a") && $0.hasComment == 1 }.map(\.number)
        if fails.isEmpty && comments.isEmpty {
            session.log("QA passed: \(fileRel)")
            session.updateRunState(stage: "approved")
            if !session.runID.isEmpty {
                session.notify(title: "Ready to merge", message: "QA passed (\(fileRel)). Next: scripts/run-plan.sh merge \(session.runID)\(session.wordingNote())")
            } else {
                session.notify(title: "Ready to merge", message: "QA passed (\(fileRel)). Merge the branch.\(session.wordingNote())")
            }
            return
        }

        let qround = session.qaRound() + 1
        let q = session.questionsSum()
        let beforeHeadings = session.blockingQuestionHeadings()
        let qaScopeNote = session.runID.isEmpty ? "" : " Plan file: \(session.planFileRel). Questions file: \(session.questionsRel). Name fix tasks \(session.runID)-NN-<slug>.md."
        let failsStr = fails.isEmpty ? "none" : fails.joined(separator: " ")
        let commentsStr = comments.isEmpty ? "none" : comments.joined(separator: " ")

        session.log("QA round \(qround) (\(session.plannerRunner)/\(session.plannerModel)): failed use cases \(failsStr); comments on \(commentsStr)")
        let ok = AgentRunner.runHeadless(
            role: "planner",
            runner: session.plannerRunner,
            model: session.plannerModel,
            logURL: session.runDir.appendingPathComponent("logs/qa-\(qround).log"),
            prompt: "Act as the Planner (AGENTS.md, \(session.automationDoc) section Planner, QA failures\(session.stackAutoNote)). QA file: \(fileRel).\(qaScopeNote) Failed use cases: \(failsStr). Use cases with comments: \(commentsStr). Add the next Results table as '## Results, round \(qround + 1)'.",
            tools: session.plannerTools,
            settingsFile: session.claudeAutoSettings,
            cwd: session.repoRoot,
            env: session.env
        )
        if !ok {
            try session.die("Planner failed on the QA failures (\(session.plannerRunner) error or usage limit). See planning/run/logs/qa-\(qround).log")
        }
        let (pathsOK, _) = try session.verifyChangedPaths(role: "planner_reviewer")
        if !pathsOK { try session.die("Planner modified files outside planning/. Inspect git status.") }

        _ = try ProcessRunner.git(["add", "-A"], cwd: session.repoRoot, check: true)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "Add fix tasks after QA round \(qround)"], cwd: session.repoRoot, check: true)
        try "\(qround)\n".write(to: session.runDir.appendingPathComponent("qa-round"), atomically: true, encoding: .utf8)
        try "0\n".write(to: session.runDir.appendingPathComponent("review-round"), atomically: true, encoding: .utf8)

        if session.questionsSum() != q {
            let (tStatus, _) = try session.triageQuestions(ctxTag: "qa-\(qround)", beforeHeadings: beforeHeadings, taskRel: "")
            if tStatus == .resolved || tStatus == .answered {
                if session.qaAutoResumed < 1 {
                    session.qaAutoResumed += 1
                    session.log("QA round \(qround) questions resolved; resuming QA planning")
                    try cmdQAResume(session: session)
                    return
                }
                session.notify(title: "QA questions resolved", message: "QA round \(qround): specs updated. Run: \(session.runCmdPrefix) qa --resume")
            } else {
                session.notify(title: "QA fix tasks have questions", message: "QA round \(qround): run \(session.runCmdPrefix) answer, then \(session.runCmdPrefix) qa --resume")
            }
        } else {
            session.notify(title: "Fix tasks ready", message: "QA round \(qround): review planning/tasks/pending/ and the new Results table in \(fileRel) for approval, then run: \(session.runCmdPrefix) execute")
        }
    }

    private static func cmdQAResume(session: RunPlanSession) throws {
        let fileRel = session.qaFileRel()
        let fileURL = session.repoRoot.appendingPathComponent(fileRel)
        guard !fileRel.isEmpty && FileManager.default.fileExists(atPath: fileURL.path) else {
            try session.die("\(session.planFileRel) names no QA file that exists (line 'QA: planning/qa/...').")
        }
        let qround = session.qaRound()
        guard qround > 0 else { try session.die("No QA round to resume. Run: \(session.runCmdPrefix) qa") }
        try session.ensureBranch()
        let q = session.questionsSum()
        let beforeHeadings = session.blockingQuestionHeadings()
        let qaScopeNote = session.runID.isEmpty ? "" : " Plan file: \(session.planFileRel). Questions file: \(session.questionsRel). Name fix tasks \(session.runID)-NN-<slug>.md."

        session.log("QA round \(qround) resumed (\(session.plannerRunner)/\(session.plannerModel)) after the design answers")
        let ok = AgentRunner.runHeadless(
            role: "planner",
            runner: session.plannerRunner,
            model: session.plannerModel,
            logURL: session.runDir.appendingPathComponent("logs/qa-\(qround)-resume.log"),
            prompt: "Act as the Planner (AGENTS.md, \(session.automationDoc) section Planner, QA failures, Resume\(session.stackAutoNote)). QA file: \(fileRel).\(qaScopeNote) Resume QA round \(qround).",
            tools: session.plannerTools,
            settingsFile: session.claudeAutoSettings,
            cwd: session.repoRoot,
            env: session.env
        )
        if !ok {
            try session.die("Planner failed on the QA resume (\(session.plannerRunner) error or usage limit). See planning/run/logs/qa-\(qround)-resume.log")
        }
        let (pathsOK, _) = try session.verifyChangedPaths(role: "planner_reviewer")
        if !pathsOK { try session.die("Planner modified files outside planning/. Inspect git status.") }
        _ = try ProcessRunner.git(["add", "-A"], cwd: session.repoRoot, check: true)
        _ = try ProcessRunner.git(["commit", "-q", "-m", "Add fix tasks after the answers to QA round \(qround)"], cwd: session.repoRoot, check: true)

        if session.questionsSum() != q {
            let (tStatus, _) = try session.triageQuestions(ctxTag: "qa-\(qround)-resume", beforeHeadings: beforeHeadings, taskRel: "")
            if tStatus == .resolved || tStatus == .answered {
                session.notify(title: "QA questions resolved", message: "QA round \(qround): specs updated. Run: \(session.runCmdPrefix) qa --resume")
            } else {
                session.notify(title: "QA fix tasks have questions", message: "QA round \(qround): run \(session.runCmdPrefix) answer, then \(session.runCmdPrefix) qa --resume")
            }
        } else {
            session.notify(title: "Fix tasks ready", message: "QA round \(qround): review planning/tasks/pending/ and the last Results table in \(fileRel) for approval, then run: \(session.runCmdPrefix) execute")
        }
    }

    // MARK: - answer

    private static func cmdAnswer(session: RunPlanSession) throws {
        if !(try session.changedPaths()).isEmpty {
            try session.die("Working tree not clean. Commit or stash first.")
        }
        guard FileManager.default.fileExists(atPath: session.questionsURL.path) else {
            print("No open questions (\(session.questionsRel) does not exist).")
            return
        }

        let qText = (try? String(contentsOf: session.questionsURL, encoding: .utf8)) ?? ""
        let secs = Arbiter.parseQuestions(qText)
        let blockingCount = secs.filter { $0.severity == "blocking" }.count
        var wordingCount = secs.filter { $0.severity == "wording" }.count

        if blockingCount == 0 && wordingCount == 0 {
            print("No open questions in \(session.questionsRel).")
            return
        }

        let df = DateFormatter()
        df.dateFormat = "HHmmss"

        if blockingCount > 0 {
            session.log("Answering \(blockingCount) blocking question(s) in \(session.questionsRel)")
            let (tStatus, _) = try session.triageQuestions(ctxTag: "answer-\(df.string(from: Date()))", beforeHeadings: nil, taskRel: "")
            if tStatus == .quit {
                try session.die("Stopped answering questions. Re-run: \(session.runCmdPrefix) answer")
            }
        }

        wordingCount = session.wordingQuestionsCount()
        if wordingCount > 0 {
            if !TTYIO.hasTTY(environment: session.env) {
                session.log("\(wordingCount) wording-only spec note(s) remain in \(session.questionsRel) (run interactively to apply).")
            } else {
                TTYIO.printTTY("\n=== Wording-only spec notes (\(wordingCount)) ===\n\n")
                let curTxt = (try? String(contentsOf: session.questionsURL, encoding: .utf8)) ?? ""
                let wSecs = Arbiter.parseQuestions(curTxt).filter { $0.severity == "wording" }
                for (i, sec) in wSecs.enumerated() {
                    TTYIO.printTTY("\(i + 1). \(sec.heading)\n")
                    for ln in sec.body.components(separatedBy: "\n").dropFirst() where !ln.trimmingCharacters(in: .whitespaces).isEmpty {
                        TTYIO.printTTY("   \(ln)\n")
                    }
                    TTYIO.printTTY("\n")
                }

                while true {
                    let ans = TTYIO.readLineTTY(prompt: "  [a] apply all wording edits to docs/spec/   [c] copy for Design Chat   [d] discuss inline (\(session.arbiterRunner))   [s] leave for later\n> ") ?? "s"
                    switch ans.lowercased() {
                    case "a":
                        if session.arbiterRunner == "claude" && !FileManager.default.fileExists(atPath: session.claudeSpecSettings.path) {
                            TTYIO.printTTY("Missing \(session.claudeSpecSettings.path) — run: \(session.config.harnessRelDir)/bin/harness sync\n")
                            continue
                        }
                        let wTag = "wording-\(df.string(from: Date()))"
                        let wLog = session.runDir.appendingPathComponent("logs/spec-apply-\(wTag).log")
                        let snap = try Arbiter.collectDisallowedState(allowGlobs: [], cwd: session.repoRoot)
                        let ok = AgentRunner.runHeadless(
                            role: "spec_applier",
                            runner: session.arbiterRunner,
                            model: session.arbiterModel,
                            logURL: wLog,
                            prompt: "Act as the Spec Applier (\(session.automationDoc), Spec Applier). The developer approved applying every 'Severity: wording' entry in \(session.questionsRel). Apply each entry's Proposed wording to the target file it names (following \(session.config.harnessRelDir)/core/docs/DOC-FORMAT.md for docs/spec/), and remove the applied wording entries from \(session.questionsRel). Leave any blocking questions untouched. Do not make any unrelated edits.",
                            tools: "Read,Grep,Glob,Write,Edit",
                            settingsFile: session.claudeSpecSettings,
                            cwd: session.repoRoot,
                            env: session.env
                        )
                        if ok {
                            if try session.commitApprovedChanges(before: snap, message: "Apply wording notes") {
                                session.log("Applied wording-only notes")
                            } else {
                                TTYIO.printTTY("Warning: Spec Applier made no changes (see \(FileUtilities.relativePath(from: session.repoRoot, to: wLog))).\n")
                            }
                            break
                        } else {
                            TTYIO.printTTY("Spec Applier failed (see \(FileUtilities.relativePath(from: session.repoRoot, to: wLog))). Choose another option.\n")
                            continue
                        }
                    case "c":
                        session.refreshMirror()
                        let baseBranch = session.baseBranchName()
                        let wBrief = session.arbiterDir.appendingPathComponent("wording-chat-brief.md")
                        let brief = Arbiter.buildChatBrief(
                            qPath: session.questionsURL,
                            arbiterPath: nil,
                            baseCommit: session.currentBaseCommit(),
                            includeWording: true,
                            cwd: session.repoRoot,
                            questionsRel: session.questionsRel,
                            runID: session.runID,
                            baseBranch: baseBranch
                        )
                        try (brief + "\n").write(to: wBrief, atomically: true, encoding: .utf8)
                        if TTYIO.copyToClipboard(brief + "\n", environment: session.env) {
                            TTYIO.printTTY("\nCopied wording notes brief to clipboard (also saved to \(FileUtilities.relativePath(from: session.repoRoot, to: wBrief))).\n")
                        } else {
                            TTYIO.printTTY("\n--- Copy this into your Design Chat ---\n\(brief)\n---------------------------------------\n")
                        }
                        if !session.runID.isEmpty {
                            while true {
                                let waitAns = TTYIO.readLineTTY(prompt: "Apply & commit wording edits on '\(baseBranch)' (or resolve via MCP), then press Enter to sync into auto/\(session.runID) (or \"s\" to skip): ") ?? "s"
                                if waitAns.lowercased() == "s" { break }
                                if session.wordingQuestionsCount() == 0 {
                                    session.refreshMirror()
                                    break
                                }
                                do {
                                    _ = try DesignerBridge.resolveQuestionFromMain(
                                        slug: session.runID,
                                        questionTarget: "all-wording",
                                        syncSpecs: true,
                                        allowNoSpecChange: false,
                                        startDir: session.repoRoot
                                    )
                                    session.log("Synced wording notes from \(baseBranch)")
                                    break
                                } catch DesignerBridgeError.noSpecChangesOnMain {
                                    let confirm = TTYIO.readLineTTY(prompt: "No new committed docs/spec/ changes found on '\(baseBranch)'. Clear wording notes anyway? [y/N]: ") ?? "n"
                                    if confirm.lowercased() == "y" {
                                        _ = try DesignerBridge.resolveQuestionFromMain(
                                            slug: session.runID,
                                            questionTarget: "all-wording",
                                            syncSpecs: false,
                                            allowNoSpecChange: true,
                                            startDir: session.repoRoot
                                        )
                                        break
                                    }
                                } catch let err as DesignerBridgeError {
                                    TTYIO.printTTY("\(err)\n")
                                }
                            }
                        } else {
                            _ = TTYIO.readLineTTY(prompt: "Apply them in your Design Chat, then press Enter: ")
                            try session.commitSpecChanges(message: "Apply spec wording notes (design chat)")
                        }
                        break
                    case "d":
                        let snap = try Arbiter.collectDisallowedState(allowGlobs: [], cwd: session.repoRoot)
                        _ = AgentRunner.runInteractive(
                            role: "discuss",
                            runner: session.arbiterRunner,
                            model: session.arbiterModel,
                            prompt: "Let's review and apply the 'Severity: wording' notes in \(session.questionsRel) to the target file(s) they name (following \(session.config.harnessRelDir)/core/docs/DOC-FORMAT.md for docs/spec/), then remove the applied entries from \(session.questionsRel).",
                            settingsFile: session.claudeSpecSettings,
                            harnessRelDir: session.config.harnessRelDir,
                            cwd: session.repoRoot,
                            env: session.env
                        )
                        _ = try? session.commitApprovedChanges(before: snap, message: "Apply wording notes (inline design)")
                        break
                    case "s":
                        session.log("Left wording-only spec notes for later")
                        break
                    default:
                        continue
                    }
                    break
                }
            }
        }

        let remTxt = (try? String(contentsOf: session.questionsURL, encoding: .utf8)) ?? ""
        let remSecs = Arbiter.parseQuestions(remTxt)
        let remB = remSecs.filter { $0.severity == "blocking" }.count
        let remW = remSecs.filter { $0.severity == "wording" }.count
        let left = session.listPendingTasks().count
        print("\nRemaining in \(session.questionsRel): \(remB) blocking, \(remW) wording.")
        if remB == 0 && left > 0 {
            print("Next: \(session.runCmdPrefix) execute")
        }
    }
}
