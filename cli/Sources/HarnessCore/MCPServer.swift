import Foundation

/// Built-in STDIO JSON-RPC 2.0 MCP server exposing Designer <-> Planner harness tools.
/// Hard-disabled whenever `HARNESS_HEADLESS=1` is set (automatically set by `AgentRunner.runHeadless`),
/// whenever launched against a parallel-run worktree slot, or when `"harness"` is listed in
/// `disabledMcpServers` in `harness.json` — ensuring automated Executor/Tester/Planner/Reviewer
/// agents can never invoke Designer control tools.
public enum MCPServer {
    public static let supportedProtocolVersion = "2024-11-05"

    private static func gitTopLevel(in dir: URL, environment: [String: String]) -> URL? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        guard let res = try? ProcessRunner.git(["rev-parse", "--show-toplevel"], cwd: dir, environment: environment, check: false),
              res.succeeded else {
            return nil
        }
        let top = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !top.isEmpty else { return nil }
        return URL(fileURLWithPath: top).standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Resolves the project repository root for `harness mcp`.
    /// Precedence:
    ///   1. Explicit `--repo <path>` (normalized to its Git toplevel when inside a Git repo).
    ///   2. `HARNESS_PROJECT_ROOT` environment variable.
    ///   3. Process CWD (when inside a Git repository).
    ///   4. `$HARNESS_DIR/..` fallback (exported by `.harness/bin/harness-exec` when an MCP host
    ///      spawns the server from `/` or `/tmp`).
    ///   5. Process CWD as final fallback.
    public static func resolveProjectRoot(
        explicitRepo: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        cwd: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) -> URL {
        if let explicitRepo {
            let resolved = explicitRepo.standardizedFileURL.resolvingSymlinksInPath()
            return gitTopLevel(in: resolved, environment: environment) ?? resolved
        }
        if let envRoot = environment["HARNESS_PROJECT_ROOT"], !envRoot.isEmpty {
            let resolved = URL(fileURLWithPath: envRoot).standardizedFileURL.resolvingSymlinksInPath()
            return gitTopLevel(in: resolved, environment: environment) ?? resolved
        }
        let resolvedCWD = cwd.standardizedFileURL.resolvingSymlinksInPath()
        if let top = gitTopLevel(in: resolvedCWD, environment: environment) {
            return top
        }
        if let rawHarnessDir = environment["HARNESS_DIR"], !rawHarnessDir.isEmpty {
            let harnessURL = URL(fileURLWithPath: rawHarnessDir).standardizedFileURL.resolvingSymlinksInPath()
            let parent = harnessURL.deletingLastPathComponent()
            if let top = gitTopLevel(in: parent, environment: environment) {
                return top
            }
            if FileManager.default.fileExists(atPath: parent.appendingPathComponent("harness.json").path) {
                return parent
            }
            if let top = gitTopLevel(in: harnessURL, environment: environment) {
                return top
            }
            return parent
        }
        return resolvedCWD
    }

    /// Returns `true` when `harness.json` explicitly disables the built-in `harness` MCP server.
    public static func isDisabledInManifest(projectRoot: URL) -> Bool {
        let manifestURL = projectRoot.appendingPathComponent("harness.json")
        guard let doc = try? HarnessConfig.loadJSONObject(at: manifestURL),
              let disabled = doc["disabledMcpServers"] as? [String] else {
            return false
        }
        return disabled.contains("harness")
    }

    /// Returns `true` when `projectRoot` is a linked harness parallel-run worktree slot
    /// (registered in `<commonDir>/harness-runs/slots.json`), providing defense-in-depth
    /// isolation even if an external MCP host strips `HARNESS_HEADLESS=1`.
    public static func isHarnessSlotWorktree(_ projectRoot: URL) -> Bool {
        let resolved = projectRoot.standardizedFileURL.resolvingSymlinksInPath()
        guard let (mainRoot, commonDir) = try? RunsManager.getRepoTopology(startDir: resolved),
              resolved.path != mainRoot.path else {
            return false
        }
        let slotsURL = commonDir.appendingPathComponent("harness-runs/slots.json")
        guard let slotsDoc = try? HarnessConfig.loadJSONObject(at: slotsURL),
              let slots = slotsDoc["slots"] as? [String: [String: Any]] else {
            return false
        }
        for entry in slots.values {
            if let wtStr = entry["path"] as? String, !wtStr.isEmpty {
                let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
                if resolved.path == wt.path || resolved.path.hasPrefix(wt.path + "/") {
                    return true
                }
            }
        }
        return false
    }

    /// Runs the blocking STDIO JSON-RPC loop until EOF.
    public static func run(
        projectRoot: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int32 {
        let root = resolveProjectRoot(explicitRepo: projectRoot, environment: environment)

        while let line = Swift.readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            guard let data = trimmed.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": NSNull(),
                    "error": ["code": -32700, "message": "Parse error"],
                ])
                continue
            }

            if let response = handleRequest(obj, projectRoot: root, environment: environment) {
                writeJSON(response)
            }
        }
        return 0
    }

    private static func writeJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return
        }
        PlatformUtils.writeStdout(str + "\n")
        PlatformUtils.flushStdout()
    }

    /// Processes a single parsed JSON-RPC 2.0 request. Returns `nil` for notifications (no `id`).
    public static func handleRequest(
        _ req: [String: Any],
        projectRoot: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: Any]? {
        let hasID = req.keys.contains("id")
        let reqID: Any = req["id"] ?? NSNull()
        guard let method = req["method"] as? String else {
            guard hasID else { return nil }
            return errorResponse(id: reqID, code: -32600, message: "Invalid Request: missing method")
        }

        // Notifications have no `id` and expect no reply.
        if !hasID {
            return nil
        }

        let params = (req["params"] as? [String: Any]) ?? [:]
        let isHeadless = environment["HARNESS_HEADLESS"] == "1" || isHarnessSlotWorktree(projectRoot)
        let isDisabled = isDisabledInManifest(projectRoot: projectRoot)

        switch method {
        case "initialize":
            let clientVersion = (params["protocolVersion"] as? String) ?? supportedProtocolVersion
            return okResponse(id: reqID, result: [
                "protocolVersion": clientVersion,
                "capabilities": [
                    "tools": [String: Any](),
                ],
                "serverInfo": [
                    "name": "agent-harness",
                    "version": HarnessVersion.current,
                ],
            ])

        case "ping":
            return okResponse(id: reqID, result: [String: Any]())

        case "tools/list":
            return okResponse(id: reqID, result: [
                "tools": (isHeadless || isDisabled) ? [] : toolDefinitions(),
            ])

        case "tools/call":
            if isHeadless {
                return toolTextResult(
                    id: reqID,
                    text: "error: Harness Designer MCP tools are disabled during headless automated agent runs.",
                    isError: true
                )
            }
            if isDisabled {
                return toolTextResult(
                    id: reqID,
                    text: "error: Harness Designer MCP server is disabled in harness.json (disabledMcpServers).",
                    isError: true
                )
            }
            guard let toolName = params["name"] as? String, !toolName.isEmpty else {
                return errorResponse(id: reqID, code: -32602, message: "Invalid params: missing tool name")
            }
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            let (text, isErr) = dispatchTool(name: toolName, args: args, projectRoot: projectRoot, environment: environment)
            return toolTextResult(id: reqID, text: text, isError: isErr)

        default:
            return errorResponse(id: reqID, code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func okResponse(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static func toolTextResult(id: Any, text: String, isError: Bool) -> [String: Any] {
        okResponse(id: id, result: [
            "content": [
                ["type": "text", "text": text],
            ],
            "isError": isError,
        ])
    }

    // MARK: - Tool Schemas

    public static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "harness_status",
                "description": "Show repository identity (projectName, repoRoot), main branch spec cleanliness, and all active parallel harness runs (slots, stages, pending tasks, blocking/wording questions, review verdicts, spec sync drift, and mirror paths).",
                "inputSchema": [
                    "type": "object",
                    "properties": [String: Any](),
                ],
            ],
            [
                "name": "harness_read_run",
                "description": "Read artifacts from an active parallel run worktree (plan, pending tasks, open questions, Spec Arbiter analysis, review / Sign-off Brief, feedback) without leaving the main repo folder.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "slug": [
                            "type": "string",
                            "description": "Run slug (e.g. 'billing'), or 'single' to inspect single-run planning files in the main repo.",
                        ],
                        "section": [
                            "type": "string",
                            "enum": ["summary", "plan", "tasks", "questions", "arbiter", "review", "feedback", "all"],
                            "description": "Which artifact section to read (defaults to 'summary').",
                        ],
                        "task_id": [
                            "type": "string",
                            "description": "Optional specific task ID (e.g. 'billing-01' or '001') to read in full from pending/ or done/.",
                        ],
                    ],
                    "required": ["slug"],
                ],
            ],
            [
                "name": "harness_write_brief",
                "description": "Write a concise 10-20 line phase design brief (key tradeoffs, rejected alternatives, deliberate deferrals) to planning/run/briefs/<slug>.md on main so the Planner and Spec Arbiter inherit design intent.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "slug": [
                            "type": "string",
                            "description": "Parallel run slug (1-32 lowercase letters, digits, or hyphens).",
                        ],
                        "content": [
                            "type": "string",
                            "description": "Markdown content for the design brief.",
                        ],
                    ],
                    "required": ["slug", "content"],
                ],
            ],
            [
                "name": "harness_plan",
                "description": "Start planning for a parallel run slug in an isolated worktree (auto/<slug>). Requires docs/spec/ and docs/design/ to be committed on main first (never auto-commits on main). Runs asynchronously by default so MCP calls never time out; poll with harness_status / harness_read_run.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "slug": [
                            "type": "string",
                            "description": "Parallel run slug (e.g. 'billing').",
                        ],
                        "topic": [
                            "type": "string",
                            "description": "Phase prompt for the Planner: specs, rule IDs, and out-of-scope boundaries.",
                        ],
                        "base": [
                            "type": "string",
                            "description": "Optional git base ref (defaults to main).",
                        ],
                        "wait": [
                            "type": "boolean",
                            "description": "If true, wait synchronously until planning finishes (defaults to false).",
                        ],
                    ],
                    "required": ["slug", "topic"],
                ],
            ],
            [
                "name": "harness_execute",
                "description": "Start executing an approved parallel run plan (Executor, Tester, and automated Reviewer) in its isolated worktree. ONLY call after showing the plan summary to the human developer and receiving explicit approval to execute.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "slug": [
                            "type": "string",
                            "description": "Parallel run slug whose plan has been reviewed and approved by the developer.",
                        ],
                        "confirmed_by_human": [
                            "type": "boolean",
                            "description": "Must be true, confirming the developer explicitly approved running execute for this plan.",
                        ],
                        "wait": [
                            "type": "boolean",
                            "description": "If true, wait synchronously until execution finishes (defaults to false).",
                        ],
                    ],
                    "required": ["slug", "confirmed_by_human"],
                ],
            ],
            [
                "name": "harness_resolve_question",
                "description": "After docs/spec/ has been updated and committed on main, sync those spec changes into auto/<slug> and remove the answered question (or 'all-wording') from planning/questions/<slug>.md. Never auto-commits on main.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "slug": [
                            "type": "string",
                            "description": "Parallel run slug.",
                        ],
                        "question_id": [
                            "type": "string",
                            "description": "Question ID (e.g. 'Q1'), exact section heading, or 'all-wording' to clear all wording-only notes.",
                        ],
                        "sync_specs": [
                            "type": "boolean",
                            "description": "Sync committed docs/spec/ and docs/design/ from main into auto/<slug> before clearing (default true).",
                        ],
                        "allow_no_spec_change": [
                            "type": "boolean",
                            "description": "Allow resolving even if no new docs/spec/ commit was made on main (default false).",
                        ],
                        "force_spec_sync": [
                            "type": "boolean",
                            "description": "Force overwrite if the same spec file was edited in both main and auto/<slug> (default false).",
                        ],
                    ],
                    "required": ["slug", "question_id"],
                ],
            ],
            [
                "name": "harness_sync_specs",
                "description": "Pull committed docs/spec/ and docs/design/ updates from main into one active run worktree (or all active runs if slug is omitted). Never auto-commits on main.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "slug": [
                            "type": "string",
                            "description": "Optional run slug; omit to sync all active parallel runs.",
                        ],
                        "force": [
                            "type": "boolean",
                            "description": "Overwrite conflicting spec files in the worktree with main's version (default false).",
                        ],
                    ],
                ],
            ],
        ]
    }

    // MARK: - Tool Dispatch

    private static func dispatchTool(
        name: String,
        args: [String: Any],
        projectRoot: URL,
        environment: [String: String]
    ) -> (text: String, isError: Bool) {
        do {
            switch name {
            case "harness_status":
                return (try toolStatus(projectRoot: projectRoot), false)
            case "harness_read_run":
                return try toolReadRun(args: args, projectRoot: projectRoot)
            case "harness_write_brief":
                return try toolWriteBrief(args: args, projectRoot: projectRoot)
            case "harness_plan":
                return try toolPlan(args: args, projectRoot: projectRoot, environment: environment)
            case "harness_execute":
                return try toolExecute(args: args, projectRoot: projectRoot, environment: environment)
            case "harness_resolve_question":
                return try toolResolveQuestion(args: args, projectRoot: projectRoot)
            case "harness_sync_specs":
                return try toolSyncSpecs(args: args, projectRoot: projectRoot)
            default:
                return ("error: unknown tool '\(name)'", true)
            }
        } catch {
            return ("error: \(error)", true)
        }
    }

    // MARK: - Tool Implementations

    private static func resolveProjectName(mainRoot: URL) -> String {
        let manifestURL = mainRoot.appendingPathComponent("harness.json")
        if let doc = try? HarnessConfig.loadJSONObject(at: manifestURL),
           let name = doc["projectName"] as? String,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return mainRoot.lastPathComponent
    }

    private static func toolStatus(projectRoot: URL) throws -> String {
        let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: projectRoot)
        let projectName = resolveProjectName(mainRoot: mainRoot)
        let baseBranch = RunsManager.defaultBaseBranch(mainRoot: mainRoot)
        let headShort = (try? ProcessRunner.git(["rev-parse", "--short", "HEAD"], cwd: mainRoot, check: false))?
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dirtySpecs = DesignerBridge.dirtySpecPaths(in: mainRoot)

        let slotsURL = commonDir.appendingPathComponent("harness-runs/slots.json")
        let slotsDoc = (try? HarnessConfig.loadJSONObject(at: slotsURL)) ?? [:]
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]

        var activeRuns: [[String: Any]] = []
        var freeSlots: [String] = []

        for key in slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
            guard let entry = slots[key] else { continue }
            guard let slug = entry["run"] as? String, !slug.isEmpty, let wtStr = entry["path"] as? String else {
                freeSlots.append(key)
                continue
            }
            let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
            let branch = (entry["branch"] as? String) ?? "auto/\(slug)"
            let metaURL = commonDir.appendingPathComponent("harness-runs/runs/\(slug).json")
            let meta = (try? HarnessConfig.loadJSONObject(at: metaURL)) ?? [:]
            let alive = (meta["pid"] as? Int).map { PlatformUtils.pidAlive(Int32($0)) } ?? false

            let pendingDir = wt.appendingPathComponent("planning/tasks/pending")
            let pendingCount = ((try? FileManager.default.contentsOfDirectory(atPath: pendingDir.path)) ?? [])
                .filter { $0.hasPrefix("\(slug)-") && $0.hasSuffix(".md") }.count

            let qPath = wt.appendingPathComponent("planning/questions/\(slug).md")
            let qSecs = ((try? String(contentsOf: qPath, encoding: .utf8)).map { Arbiter.parseQuestions($0) }) ?? []
            let bq = qSecs.filter { $0.severity == "blocking" }.count
            let wq = qSecs.filter { $0.severity == "wording" }.count

            let (revFile, verdict) = DesignerBridge.latestReviewInfo(wt: wt, slug: slug, branch: branch)
            let syncSt = DesignerBridge.specSyncStatus(mainRoot: mainRoot, worktree: wt, baseBranch: baseBranch)

            DesignerBridge.refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: slug)

            activeRuns.append([
                "slug": slug,
                "slot": Int(key) ?? 1,
                "branch": branch,
                "stage": (meta["stage"] as? String) ?? "idle",
                "task": (meta["task"] as? String) ?? "",
                "attempt": (meta["attempt"] as? Int) ?? 0,
                "running": alive,
                "pendingTasks": pendingCount,
                "blockingQuestions": bq,
                "wordingQuestions": wq,
                "reviewVerdict": verdict,
                "latestReview": revFile,
                "specsAheadOnMain": syncSt.aheadOnMain,
                "specsAheadInWorktree": syncSt.aheadInWorktree,
                "specsOverlapping": syncSt.overlapping,
                "mirrorPath": "planning/run/active/\(slug)/",
                "updated": (meta["updated"] as? String) ?? (entry["updated"] as? String) ?? "",
            ])
        }

        let payload: [String: Any] = [
            "projectName": projectName,
            "repoRoot": mainRoot.path,
            "mainBranch": baseBranch,
            "mainHead": headShort,
            "dirtySpecPathsOnMain": dirtySpecs,
            "activeRuns": activeRuns,
            "warmFreeSlots": freeSlots,
        ]
        return try PlatformUtils.prettyJSON(payload, sortedKeys: true)
    }

    private static func toolReadRun(args: [String: Any], projectRoot: URL) throws -> (String, Bool) {
        guard let slug = args["slug"] as? String, !slug.isEmpty else {
            return ("error: missing required parameter 'slug'", true)
        }
        let section = ((args["section"] as? String) ?? "summary").lowercased()
        let taskID = (args["task_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: projectRoot)
        let projectName = resolveProjectName(mainRoot: mainRoot)
        let fm = FileManager.default

        let isSingle = (slug == "single")
        let targetRoot: URL
        let planRel: String
        let questionsRel: String
        let feedbackRel: String
        let branch: String

        if isSingle {
            targetRoot = mainRoot
            planRel = "planning/PLAN.md"
            questionsRel = "planning/QUESTIONS.md"
            feedbackRel = "planning/FEEDBACK.md"
            branch = (try? ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: mainRoot, check: false))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "main"
        } else {
            try RunsManager.validateSlug(slug)
            guard let wt = try RunsManager.worktreeURL(forRun: slug, startDir: mainRoot) else {
                return ("error: \(DesignerBridgeError.runNotFound(slug))", true)
            }
            targetRoot = wt
            planRel = "planning/plans/\(slug).md"
            questionsRel = "planning/questions/\(slug).md"
            feedbackRel = "planning/feedback/\(slug).md"
            branch = "auto/\(slug)"
            DesignerBridge.refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: slug)
        }

        // Direct task lookup if task_id is specified.
        if !taskID.isEmpty {
            for sub in ["planning/tasks/pending", "planning/tasks/done"] {
                let dir = targetRoot.appendingPathComponent(sub)
                let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.lastPathComponent.hasPrefix("\(taskID)-") && $0.lastPathComponent.hasSuffix(".md") }
                if let match = files.first, let body = try? String(contentsOf: match, encoding: .utf8) {
                    return ("# Task file: \(sub)/\(match.lastPathComponent)\n- Project: `\(projectName)` (`\(mainRoot.path)`)\n\n\(body)", false)
                }
            }
            return ("error: task '\(taskID)' not found in pending/ or done/ for run '\(slug)'.", true)
        }

        var parts: [String] = []

        func appendFile(_ title: String, rel: String) {
            let url = targetRoot.appendingPathComponent(rel)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                parts.append("## \(title) (`\(rel)`)\n\n\(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            } else {
                parts.append("## \(title) (`\(rel)`)\n\n*(not present)*")
            }
        }

        let pendingDir = targetRoot.appendingPathComponent("planning/tasks/pending")
        let pendingFiles = ((try? fm.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { url in
                let n = url.lastPathComponent
                guard n.hasSuffix(".md") else { return false }
                return isSingle || n.hasPrefix("\(slug)-")
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let (revRel, verdict) = DesignerBridge.latestReviewInfo(wt: targetRoot, slug: isSingle ? "" : slug, branch: branch)

        if section == "summary" || section == "all" {
            var headerLines = [
                "# Run: `\(slug)` (`\(branch)`)",
                "- Project: `\(projectName)` (`\(mainRoot.path)`)",
                "- Pending tasks: \(pendingFiles.count)",
            ]
            if !isSingle {
                let metaURL = commonDir.appendingPathComponent("harness-runs/runs/\(slug).json")
                let meta = (try? HarnessConfig.loadJSONObject(at: metaURL)) ?? [:]
                let stage = (meta["stage"] as? String) ?? "idle"
                let running = (meta["pid"] as? Int).map { PlatformUtils.pidAlive(Int32($0)) } ?? false
                headerLines.append("- Stage: `\(stage)`" + (running ? " (running)" : ""))
                headerLines.append("- Read-only mirror on main: `planning/run/active/\(slug)/`")
                let syncSt = DesignerBridge.specSyncStatus(
                    mainRoot: mainRoot,
                    worktree: targetRoot,
                    baseBranch: RunsManager.defaultBaseBranch(mainRoot: mainRoot)
                )
                if !syncSt.aheadOnMain.isEmpty {
                    headerLines.append("- Specs ahead on main: \(syncSt.aheadOnMain.joined(separator: ", "))")
                }
                if !syncSt.aheadInWorktree.isEmpty {
                    headerLines.append("- Specs ahead in worktree: \(syncSt.aheadInWorktree.joined(separator: ", "))")
                }
            }
            if !revRel.isEmpty {
                headerLines.append("- Latest review: `\(revRel)` (VERDICT: `\(verdict.isEmpty ? "unknown" : verdict)`)")
            }
            if let qTxt = try? String(contentsOf: targetRoot.appendingPathComponent(questionsRel), encoding: .utf8) {
                let secs = Arbiter.parseQuestions(qTxt)
                let b = secs.filter { $0.severity == "blocking" }.count
                let w = secs.filter { $0.severity == "wording" }.count
                headerLines.append("- Open questions: \(b) blocking, \(w) wording")
            }
            if !pendingFiles.isEmpty {
                headerLines.append("- Pending task files: " + pendingFiles.map { "`\($0.lastPathComponent)`" }.joined(separator: ", "))
            }
            parts.append(headerLines.joined(separator: "\n"))
        } else {
            parts.append("Project: `\(projectName)` (`\(mainRoot.path)`)")
        }

        if section == "plan" || section == "all" || section == "summary" {
            appendFile("Plan", rel: planRel)
        }
        if section == "questions" || section == "all" || section == "summary" {
            appendFile("Questions", rel: questionsRel)
        }
        if section == "tasks" || section == "all" {
            if pendingFiles.isEmpty {
                parts.append("## Pending tasks\n\n*(none)*")
            } else {
                var taskChunks: [String] = []
                for tf in pendingFiles {
                    if let body = try? String(contentsOf: tf, encoding: .utf8) {
                        taskChunks.append("### `\(tf.lastPathComponent)`\n\n\(body.trimmingCharacters(in: .whitespacesAndNewlines))")
                    }
                }
                parts.append("## Pending tasks\n\n" + taskChunks.joined(separator: "\n\n---\n\n"))
            }
        }
        if section == "arbiter" || section == "all" {
            let arbDir = targetRoot.appendingPathComponent("planning/run/arbiter")
            let reports = ((try? fm.contentsOfDirectory(at: arbDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasSuffix(".md") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            if reports.isEmpty {
                parts.append("## Spec Arbiter reports\n\n*(none)*")
            } else {
                var chunks: [String] = []
                for rep in reports {
                    if let body = try? String(contentsOf: rep, encoding: .utf8) {
                        chunks.append("### `\(rep.lastPathComponent)`\n\n\(body.trimmingCharacters(in: .whitespacesAndNewlines))")
                    }
                }
                parts.append("## Spec Arbiter reports\n\n" + chunks.joined(separator: "\n\n---\n\n"))
            }
        }
        if section == "review" || section == "all" {
            if revRel.isEmpty {
                parts.append("## Latest review\n\n*(no review yet)*")
            } else {
                appendFile("Latest review", rel: revRel)
            }
        }
        if section == "feedback" || section == "all" {
            appendFile("Sign-off feedback", rel: feedbackRel)
        }

        return (parts.joined(separator: "\n\n"), false)
    }

    private static func toolWriteBrief(args: [String: Any], projectRoot: URL) throws -> (String, Bool) {
        guard let slug = args["slug"] as? String, !slug.isEmpty else {
            return ("error: missing required parameter 'slug'", true)
        }
        guard let content = args["content"] as? String, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ("error: missing required parameter 'content'", true)
        }
        let (mainRoot, _) = try RunsManager.getRepoTopology(startDir: projectRoot)
        let (url, synced, dirtySpecs) = try DesignerBridge.writeBrief(mainRoot: mainRoot, slug: slug, content: content)
        let rel = FileUtilities.relativePath(from: mainRoot, to: url)
        var lines = [
            "Wrote design brief to `\(rel)`.",
            synced ? "Also synced to active worktree for run `\(slug)`." : "Will be copied automatically when `harness_plan` runs for `\(slug)`.",
        ]
        if !dirtySpecs.isEmpty {
            let base = RunsManager.defaultBaseBranch(mainRoot: mainRoot)
            lines.append("Reminder: uncommitted spec/design edits on `\(base)`: \(dirtySpecs.joined(separator: ", ")). Have the developer commit them on `\(base)` before calling `harness_plan`.")
        }
        return (lines.joined(separator: "\n"), false)
    }

    private static func resolveHarnessExecutable(mainRoot: URL, environment: [String: String]) -> (exec: String, prefixArgs: [String]) {
        let fm = FileManager.default
        if let arg0 = ProcessInfo.processInfo.arguments.first,
           arg0.hasSuffix("/harness") || arg0 == "harness",
           fm.isExecutableFile(atPath: arg0) {
            return (arg0, [])
        }
        let hDir = HarnessConfig.findHarnessDir(projectRoot: mainRoot, environment: environment)
        let wrapper = hDir.appendingPathComponent("bin/harness")
        if fm.isExecutableFile(atPath: wrapper.path) {
            return (wrapper.path, [])
        }
        let script = mainRoot.appendingPathComponent("scripts/run-plan.sh")
        if fm.isExecutableFile(atPath: script.path) {
            return (script.path, [])
        }
        return (wrapper.path, [])
    }

    private static func spawnBackgroundRunPlan(
        mainRoot: URL,
        worktree: URL,
        logName: String,
        runPlanArgs: [String],
        environment: [String: String]
    ) throws -> (pid: Int32, logRel: String) {
        let fm = FileManager.default
        let logURL = worktree.appendingPathComponent("planning/run/logs/\(logName)")
        try fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = fm.createFile(atPath: logURL.path, contents: nil)
        guard let logHandle = try? FileHandle(forWritingTo: logURL) else {
            throw DesignerBridgeError.message("Could not open log file: \(logURL.path)")
        }

        let (execPath, _) = resolveHarnessExecutable(mainRoot: mainRoot, environment: environment)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: execPath)
        if execPath.hasSuffix("run-plan.sh") {
            process.arguments = runPlanArgs
        } else {
            process.arguments = ["run-plan"] + runPlanArgs
        }
        process.currentDirectoryURL = mainRoot
        var childEnv = environment
        childEnv["HARNESS_PROJECT_ROOT"] = mainRoot.path
        childEnv["HARNESS_NON_INTERACTIVE"] = "1"
        childEnv.removeValue(forKey: "HARNESS_HEADLESS")
        process.environment = childEnv
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle

        try process.run()
        let pid = process.processIdentifier
        try? logHandle.close()
        return (pid, "planning/run/logs/\(logName)")
    }

    private static func checkNoLiveRun(commonDir: URL, slug: String) throws {
        let metaURL = commonDir.appendingPathComponent("harness-runs/runs/\(slug).json")
        let meta = (try? HarnessConfig.loadJSONObject(at: metaURL)) ?? [:]
        if let pid = meta["pid"] as? Int, PlatformUtils.pidAlive(Int32(pid)) {
            let stage = (meta["stage"] as? String) ?? "running"
            throw DesignerBridgeError.message("Run '\(slug)' already has an active process (stage: \(stage), pid \(pid)). Check progress with harness_status.")
        }
    }

    private static func toolPlan(args: [String: Any], projectRoot: URL, environment: [String: String]) throws -> (String, Bool) {
        guard let slug = args["slug"] as? String, !slug.isEmpty else {
            return ("error: missing required parameter 'slug'", true)
        }
        guard let topic = args["topic"] as? String, !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ("error: missing required parameter 'topic'", true)
        }
        let base = (args["base"] as? String) ?? ""
        let wait = (args["wait"] as? Bool) ?? false

        try RunsManager.validateSlug(slug)
        let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: projectRoot)
        let baseBranch = RunsManager.defaultBaseBranch(mainRoot: mainRoot)

        // Enforce A3: never auto-commit on main; require committed specs first.
        let dirtySpecs = DesignerBridge.dirtySpecPaths(in: mainRoot)
        if !dirtySpecs.isEmpty {
            return ("error: \(DesignerBridgeError.dirtySpecsOnMain(baseBranch: baseBranch, paths: dirtySpecs))", true)
        }
        try checkNoLiveRun(commonDir: commonDir, slug: slug)

        // Pre-validate slot allocation and brief copy synchronously so errors surface immediately.
        let harnessDir = HarnessConfig.findHarnessDir(projectRoot: mainRoot, environment: environment)
        let cfg = try HarnessConfig.loadMerged(projectRoot: mainRoot, harnessDir: harnessDir, environment: environment)
        let prevCwd = FileManager.default.currentDirectoryPath
        _ = FileManager.default.changeCurrentDirectoryPath(mainRoot.path)
        defer { _ = FileManager.default.changeCurrentDirectoryPath(prevCwd) }

        let effectiveWorktreeDir = !cfg.parallelWorktreeDir.isEmpty
            ? cfg.parallelWorktreeDir
            : (environment["HARNESS_WORKTREE_DIR"] ?? "")
        let ensureRC = try RunsManager.ensureRun(
            slug: slug,
            base: base,
            maxSlots: cfg.parallelMaxSlots,
            worktreeDir: effectiveWorktreeDir,
            quiet: true
        )
        guard ensureRC == 0, let wt = try RunsManager.worktreeURL(forRun: slug, startDir: mainRoot) else {
            return ("error: failed to allocate worktree slot for run '\(slug)'.", true)
        }
        let briefCopied = try DesignerBridge.copyBriefToWorktree(mainRoot: mainRoot, worktree: wt, slug: slug)

        var runArgs = ["--run", slug, "--non-interactive"]
        if !base.isEmpty { runArgs.append(contentsOf: ["--base", base]) }
        runArgs.append(contentsOf: ["plan", topic])

        if wait {
            let prevCwd = FileManager.default.currentDirectoryPath
            _ = FileManager.default.changeCurrentDirectoryPath(mainRoot.path)
            defer { _ = FileManager.default.changeCurrentDirectoryPath(prevCwd) }
            var runEnv = environment
            runEnv["HARNESS_PROJECT_ROOT"] = mainRoot.path
            runEnv["HARNESS_NON_INTERACTIVE"] = "1"
            let rc = try RunPlanOrchestrator.run(arguments: runArgs, environment: runEnv)
            DesignerBridge.refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: slug)
            let (summary, _) = try toolReadRun(args: ["slug": slug, "section": "summary"], projectRoot: mainRoot)
            if rc != 0 {
                return ("Planning exited with code \(rc).\n\n\(summary)", true)
            }
            return ("Planning completed for `\(slug)`.\n\n\(summary)", false)
        }

        let (pid, logRel) = try spawnBackgroundRunPlan(
            mainRoot: mainRoot,
            worktree: wt,
            logName: "mcp-plan.log",
            runPlanArgs: runArgs,
            environment: environment
        )
        return ([
            "Started planning for run `\(slug)` (branch `auto/\(slug)`, pid \(pid)).",
            briefCopied ? "- Design brief copied into worktree." : "- No design brief found (planning directly from `docs/spec/`).",
            "- Live log: `scripts/follow-log.sh --run \(slug)` (wrapper log: `\(logRel)`)",
            "- Read-only mirror on `\(baseBranch)`: `planning/run/active/\(slug)/`",
            "- Next: check `harness_status` until stage reaches `planned` (or `blocked`), then call `harness_read_run(slug: \"\(slug)\", section: \"plan\")` to audit the plan with the developer before approving execution.",
        ].joined(separator: "\n"), false)
    }

    private static func toolExecute(args: [String: Any], projectRoot: URL, environment: [String: String]) throws -> (String, Bool) {
        guard let slug = args["slug"] as? String, !slug.isEmpty else {
            return ("error: missing required parameter 'slug'", true)
        }
        guard (args["confirmed_by_human"] as? Bool) == true else {
            return (
                "error: `confirmed_by_human` must be true. Present the plan summary for '\(slug)' to the developer and obtain explicit confirmation before starting execution.",
                true
            )
        }
        let wait = (args["wait"] as? Bool) ?? false

        try RunsManager.validateSlug(slug)
        let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: projectRoot)
        guard let wt = try RunsManager.worktreeURL(forRun: slug, startDir: mainRoot) else {
            return ("error: \(DesignerBridgeError.runNotFound(slug))", true)
        }
        try checkNoLiveRun(commonDir: commonDir, slug: slug)

        if RunsManager.isTreeDirty(repoDir: wt) {
            return ("error: run '\(slug)' worktree (\(wt.path)) has uncommitted changes. Inspect before executing.", true)
        }

        let pendingDir = wt.appendingPathComponent("planning/tasks/pending")
        let pendingCount = ((try? FileManager.default.contentsOfDirectory(atPath: pendingDir.path)) ?? [])
            .filter { $0.hasPrefix("\(slug)-") && $0.hasSuffix(".md") }.count
        if pendingCount == 0 {
            return ("error: run '\(slug)' has 0 pending tasks. Run `harness_plan` first or inspect `harness_status`.", true)
        }

        let qPath = wt.appendingPathComponent("planning/questions/\(slug).md")
        let blocking = ((try? String(contentsOf: qPath, encoding: .utf8)).map { Arbiter.parseQuestions($0) } ?? [])
            .filter { $0.severity == "blocking" }
        if !blocking.isEmpty {
            let ids = blocking.map(\.qid).joined(separator: ", ")
            return ("error: run '\(slug)' has \(blocking.count) open blocking question(s) (\(ids)). Resolve them via `harness_resolve_question` before executing.", true)
        }

        let baseBranch = RunsManager.defaultBaseBranch(mainRoot: mainRoot)
        let syncSt = DesignerBridge.specSyncStatus(mainRoot: mainRoot, worktree: wt, baseBranch: baseBranch)
        let runArgs = ["--run", slug, "--non-interactive", "execute"]

        if wait {
            let prevCwd = FileManager.default.currentDirectoryPath
            _ = FileManager.default.changeCurrentDirectoryPath(mainRoot.path)
            defer { _ = FileManager.default.changeCurrentDirectoryPath(prevCwd) }
            var runEnv = environment
            runEnv["HARNESS_PROJECT_ROOT"] = mainRoot.path
            runEnv["HARNESS_NON_INTERACTIVE"] = "1"
            let rc = try RunPlanOrchestrator.run(arguments: runArgs, environment: runEnv)
            DesignerBridge.refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: slug)
            let (summary, _) = try toolReadRun(args: ["slug": slug, "section": "summary"], projectRoot: mainRoot)
            if rc != 0 {
                return ("Execution exited with code \(rc).\n\n\(summary)", true)
            }
            return ("Execution finished for `\(slug)`.\n\n\(summary)", false)
        }

        let (pid, logRel) = try spawnBackgroundRunPlan(
            mainRoot: mainRoot,
            worktree: wt,
            logName: "mcp-execute.log",
            runPlanArgs: runArgs,
            environment: environment
        )
        var lines = [
            "Started execution for run `\(slug)` (branch `auto/\(slug)`, \(pendingCount) pending task(s), pid \(pid)).",
            "- Follow live: `scripts/follow-log.sh --run \(slug)` (wrapper log: `\(logRel)`)",
            "- Monitor via `harness_status` or `harness_read_run(slug: \"\(slug)\")`.",
        ]
        if !syncSt.aheadOnMain.isEmpty {
            lines.append("- Note: `\(baseBranch)` has newer spec commit(s) (\(syncSt.aheadOnMain.joined(separator: ", "))) not yet synced into `auto/\(slug)`. Run `harness_sync_specs(slug: \"\(slug)\")` if this run needs them.")
        }
        return (lines.joined(separator: "\n"), false)
    }

    private static func toolResolveQuestion(args: [String: Any], projectRoot: URL) throws -> (String, Bool) {
        guard let slug = args["slug"] as? String, !slug.isEmpty else {
            return ("error: missing required parameter 'slug'", true)
        }
        guard let qid = args["question_id"] as? String, !qid.isEmpty else {
            return ("error: missing required parameter 'question_id'", true)
        }
        let syncSpecs = (args["sync_specs"] as? Bool) ?? true
        let allowNoSpec = (args["allow_no_spec_change"] as? Bool) ?? false
        let forceSync = (args["force_spec_sync"] as? Bool) ?? false

        let res = try DesignerBridge.resolveQuestionFromMain(
            slug: slug,
            questionTarget: qid,
            syncSpecs: syncSpecs,
            allowNoSpecChange: allowNoSpec,
            forceSpecSync: forceSync,
            startDir: projectRoot
        )
        var lines = [
            "Resolved \(res.removedTargets.joined(separator: ", ")) in run `\(res.slug)`.",
            res.syncedFiles.isEmpty
                ? "- Synced spec files: none"
                : "- Synced spec files from main: \(res.syncedFiles.joined(separator: ", "))",
            "- Remaining open questions: \(res.remainingBlocking) blocking, \(res.remainingWording) wording.",
        ]
        if res.remainingBlocking == 0 {
            lines.append("- Next: re-run `harness_plan` (if the Planner was blocked) or get developer confirmation to call `harness_execute(slug: \"\(res.slug)\", confirmed_by_human: true)`.")
        }
        return (lines.joined(separator: "\n"), false)
    }

    private static func toolSyncSpecs(args: [String: Any], projectRoot: URL) throws -> (String, Bool) {
        let slug = (args["slug"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let force = (args["force"] as? Bool) ?? false

        let results: [DesignerBridge.SpecSyncResult]
        if slug.isEmpty {
            results = try DesignerBridge.syncSpecsAll(force: force, startDir: projectRoot)
            if results.isEmpty {
                return ("No active parallel runs to sync.", false)
            }
        } else {
            results = [try DesignerBridge.syncSpecsFromMain(slug: slug, force: force, startDir: projectRoot)]
        }

        let lines = results.map { res -> String in
            if res.alreadyUpToDate {
                return "- `\(res.slug)`: already up to date with main."
            }
            return "- `\(res.slug)`: synced \(res.syncedFiles.count) file(s) (\(res.commitSHA)): \(res.syncedFiles.joined(separator: ", "))"
        }
        return (lines.joined(separator: "\n"), false)
    }
}
