import Foundation

public enum HarnessConfigError: Error, CustomStringConvertible {
    case missingFile(String)
    case invalidJSON(String)
    case unknownRole(String)

    public var description: String {
        switch self {
        case .missingFile(let msg): return msg
        case .invalidJSON(let msg): return msg
        case .unknownRole(let r): return "Unknown role: \(r)"
        }
    }
}

public struct HarnessConfig: @unchecked Sendable {
    public static let defaultRepo = "https://github.com/Ivanban/agent-harness.git"
    public static let defaultRef = "main"

    public static let universalProtectedPaths: [String] = [
        "docs/spec/**",
        "docs/design/**",
        ".agents/skills/**",
        ".agents/plugins/**",
        ".agents/mcp_config.json",
        ".codex/**",
        ".gemini/**",
        ".harness",
        ".harness/**",
        "harness.json",
        "scripts/**",
        ".claude/**",
        "opencode.json",
        ".opencode/**",
        ".mcp.json",
        "AGENTS.md",
        "CLAUDE.md",
    ]

    public static let universalExecutorExtraDeny: [String] = [
        "planning/tasks/done/**",
        "planning/PLAN.md",
        "planning/plans/**",
        "planning/feedback/**",
        "planning/reviews/**",
        "planning/run/**",
    ]

    public static let universalDeniedShell: [String] = [
        "git commit *",
        "git push *",
        "git reset *",
        "git rebase *",
        "git clean *",
    ]

    public let projectName: String
    public let harnessRepo: String
    public let harnessRef: String
    public let harnessRelDir: String
    public let stacks: [String]
    public let stackCLIs: [String]
    public let stackRules: [String]
    public let stackAutomation: [String]
    public let projectRules: [String]
    public let sourcePaths: [String]
    public let testPaths: [String]
    public let protectedPaths: [String]
    public let askPaths: [String]
    public let deniedShellCommands: [String]
    public let mcpServers: [String: [String: Any]]
    public let agentPlugins: [[String: Any]]
    public let prerequisites: [[String: Any]]
    public let skills: [String]
    public let stackSkillConfigs: [[String: Any]]
    public let plannerTools: [String]
    public let reviewerTools: [String]
    public let toolVars: [String: String]
    public let reviewPreflight: String
    public let reviewPreflightWhenVerification: [String]
    public let reviewLockWhenVerification: [String]
    public let slotEnvScript: String
    public let reviewContextScript: String
    public let parallelMaxSlots: Int
    public let parallelWorktreeDir: String
    public let qaTarget: String
    public let qaLanguage: String
    public let tokenBudget: Int
    public let stackManifests: [String: [String: Any]]

    public static func dedupe(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in items where !item.isEmpty && !seen.contains(item) {
            seen.insert(item)
            out.append(item)
        }
        return out
    }

    public static func globToRegex(_ pattern: String) -> NSRegularExpression {
        var p = pattern
        while p.hasPrefix("/") { p.removeFirst() }
        let chars = Array(p)
        let n = chars.count
        var i = 0
        var parts = "^"
        while i < n {
            if i + 2 < n && chars[i] == "*" && chars[i + 1] == "*" && chars[i + 2] == "/" {
                parts += "(?:.*/)?"
                i += 3
            } else if i + 1 < n && chars[i] == "*" && chars[i + 1] == "*" {
                parts += ".*"
                i += 2
            } else if chars[i] == "*" {
                parts += "[^/]*"
                i += 1
            } else if chars[i] == "?" {
                parts += "[^/]"
                i += 1
            } else {
                parts += NSRegularExpression.escapedPattern(for: String(chars[i]))
                i += 1
            }
        }
        parts += "$"
        return try! NSRegularExpression(pattern: parts)
    }

    public static func matchGlob(path: String, pattern: String) -> Bool {
        let cleanPath = FileUtilities.normalizeRelativePath(path)
        if pattern.hasSuffix("/**") {
            let prefix = FileUtilities.normalizeRelativePath(String(pattern.dropLast(3)))
            if cleanPath == prefix || cleanPath.hasPrefix(prefix + "/") {
                return true
            }
        }
        let regex = globToRegex(pattern)
        let range = NSRange(cleanPath.startIndex..., in: cleanPath)
        return regex.firstMatch(in: cleanPath, range: range) != nil
    }

    public static func findHarnessDir(
        projectRoot: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let explicit = environment["HARNESS_DIR"], !explicit.isEmpty {
            return URL(fileURLWithPath: explicit).standardizedFileURL.resolvingSymlinksInPath()
        }
        let root = projectRoot ?? findProjectRoot(environment: environment)
        let vendored = root.appendingPathComponent(".harness")
        if FileManager.default.fileExists(atPath: vendored.path) {
            return vendored.standardizedFileURL.resolvingSymlinksInPath()
        }
        return root
    }

    public static func findProjectRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        cwd: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) -> URL {
        if let envRoot = environment["HARNESS_PROJECT_ROOT"], !envRoot.isEmpty {
            return URL(fileURLWithPath: envRoot).standardizedFileURL.resolvingSymlinksInPath()
        }
        return cwd.standardizedFileURL.resolvingSymlinksInPath()
    }

    public static func loadJSONObject(at url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw HarnessConfigError.missingFile("Missing \(url.path)")
        }
        let data = try Data(contentsOf: url)
        let obj = try JSONSerialization.jsonObject(with: data)
        guard let dict = obj as? [String: Any] else {
            throw HarnessConfigError.invalidJSON("\(url.path) must contain a JSON object")
        }
        return dict
    }

    public static func loadMerged(
        projectRoot: URL? = nil,
        harnessDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> HarnessConfig {
        let pRoot = (projectRoot ?? findProjectRoot(environment: environment)).standardizedFileURL.resolvingSymlinksInPath()
        let hDir = (harnessDir ?? findHarnessDir(projectRoot: pRoot, environment: environment)).standardizedFileURL.resolvingSymlinksInPath()
        let manifestURL = pRoot.appendingPathComponent("harness.json")
        let project = try loadJSONObject(at: manifestURL)

        let stacks = (project["stacks"] as? [String]) ?? []
        var stackCLIs: [String] = []
        var protectedPaths: [String] = []
        var askPaths: [String] = []
        var deniedShell: [String] = []
        var mcpServers: [String: [String: Any]] = [:]
        var agentPlugins: [[String: Any]] = []
        var prerequisites: [[String: Any]] = []
        var stackRules: [String] = []
        var stackAutomation: [String] = []
        var stackSkillConfigs: [[String: Any]] = []
        var plannerTools: [String] = []
        var reviewerTools: [String] = []
        var toolVars: [String: String] = [:]
        var reviewPreflights: [String] = []
        var reviewPreflightVerifications: [String] = []
        var reviewLockVerifications: [String] = []
        var slotEnvScript = ""
        var reviewContextScript = ""
        var stackManifests: [String: [String: Any]] = [:]

        let relHarness = FileUtilities.relativePath(from: pRoot, to: hDir)
        let fm = FileManager.default

        // Built-in Designer <-> Planner MCP server (disabled only if listed in `disabledMcpServers`).
        // Hard-disabled for headless automated agents via HARNESS_HEADLESS=1 and excluded from automation settings.
        let agyHarnessScript = relHarness == "."
            ? "${PLUGIN_ROOT}/../../../bin/harness"
            : "${PLUGIN_ROOT}/../../../\(relHarness)/bin/harness"
        mcpServers["harness"] = [
            "recommended": true,
            "purpose": "Designer <-> Planner bridge for inspecting runs, writing briefs, triggering plans/execution, and syncing specs from main",
            "claude": [
                "command": "\(relHarness)/bin/harness",
                "args": ["mcp"],
            ],
            "opencode": [
                "type": "local",
                "command": ["\(relHarness)/bin/harness", "mcp"],
            ],
            "antigravity": [
                "command": "sh",
                "args": [agyHarnessScript, "mcp", "--repo", "${PLUGIN_ROOT}/../../.."],
                "cwd": "${PLUGIN_ROOT}/../../..",
            ],
            "codex": [
                "command": "\(relHarness)/bin/harness",
                "args": ["mcp"],
                "env_vars": [
                    "HARNESS_HEADLESS",
                    "HARNESS_AGENT_ROLE",
                    "HARNESS_PROJECT_ROOT",
                    "HARNESS_BIN_DIR",
                ],
            ],
            "gemini": [
                "command": "\(relHarness)/bin/harness",
                "args": ["mcp"],
            ],
            "roles": ["designer"],
        ]

        for stackName in stacks {
            let stackDir = hDir.appendingPathComponent("stacks/\(stackName)")
            let stackJSONURL = stackDir.appendingPathComponent("stack.json")
            guard fm.fileExists(atPath: stackJSONURL.path) else {
                throw HarnessConfigError.missingFile(
                    "Stack '\(stackName)' not found at \(stackJSONURL.path) "
                    + "(run scripts/update-harness.sh to vendor configured stacks)"
                )
            }
            let sm = try loadJSONObject(at: stackJSONURL)
            stackManifests[stackName] = sm

            if let cliName = sm["cli"] as? String, !cliName.isEmpty {
                stackCLIs.append(cliName)
            }
            protectedPaths.append(contentsOf: (sm["defaultProtectedPaths"] as? [String]) ?? [])
            askPaths.append(contentsOf: (sm["defaultAskPaths"] as? [String]) ?? [])
            deniedShell.append(contentsOf: (sm["defaultDeniedShellCommands"] as? [String]) ?? [])
            if let smMcp = sm["mcpServers"] as? [String: [String: Any]] {
                for (k, v) in smMcp { mcpServers[k] = v }
            }
            if let plugins = sm["agentPlugins"] as? [[String: Any]] {
                agentPlugins.append(contentsOf: plugins)
            }
            if let prereqs = sm["prerequisites"] as? [[String: Any]] {
                prerequisites.append(contentsOf: prereqs)
            }
            if let pf = sm["reviewPreflight"] as? String, !pf.isEmpty {
                reviewPreflights.append(pf)
            }
            reviewPreflightVerifications.append(contentsOf: (sm["reviewPreflightWhenVerification"] as? [String]) ?? [])
            reviewLockVerifications.append(contentsOf: (sm["reviewLockWhenVerification"] as? [String]) ?? [])
            if let se = sm["slotEnvScript"] as? String, !se.isEmpty {
                let cleaned = se.hasPrefix("/") ? String(se.dropFirst()) : se
                slotEnvScript = "\(relHarness)/stacks/\(stackName)/\(cleaned)"
            }
            if let rc = sm["reviewContextScript"] as? String, !rc.isEmpty {
                let cleaned = rc.hasPrefix("/") ? String(rc.dropFirst()) : rc
                reviewContextScript = "\(relHarness)/stacks/\(stackName)/\(cleaned)"
            }
            if let rt = sm["roleTools"] as? [String: [String]] {
                plannerTools.append(contentsOf: rt["planner"] ?? [])
                reviewerTools.append(contentsOf: rt["reviewer"] ?? [])
            }
            if let tv = sm["toolVars"] as? [String: Any] {
                for (k, v) in tv { toolVars[k] = "\(v)" }
            }
            if fm.fileExists(atPath: stackDir.appendingPathComponent("rules.md").path) {
                stackRules.append("\(relHarness)/stacks/\(stackName)/rules.md")
            }
            if fm.fileExists(atPath: stackDir.appendingPathComponent("automation.md").path) {
                stackAutomation.append("\(relHarness)/stacks/\(stackName)/automation.md")
            }
            if var sc = sm["skills"] as? [String: Any] {
                sc["stack"] = stackName
                stackSkillConfigs.append(sc)
            }
        }

        // Apply project overrides
        protectedPaths.append(contentsOf: (project["protectedPaths"] as? [String]) ?? [])
        askPaths.append(contentsOf: (project["askPaths"] as? [String]) ?? [])
        deniedShell.append(contentsOf: (project["deniedShellCommands"] as? [String]) ?? [])

        if let pMcp = project["mcpServers"] as? [String: [String: Any]] {
            for (k, v) in pMcp { mcpServers[k] = v }
        }
        for disabled in (project["disabledMcpServers"] as? [String]) ?? [] {
            mcpServers.removeValue(forKey: disabled)
        }

        let uniquePreflights = dedupe(reviewPreflights)
        var reviewPreflight: String
        if uniquePreflights.count == 1 {
            reviewPreflight = uniquePreflights[0]
        } else if uniquePreflights.count > 1 {
            reviewPreflight = uniquePreflights.map { "(\($0))" }.joined(separator: " && ")
        } else {
            reviewPreflight = ""
        }

        if project.keys.contains("reviewPreflight") {
            reviewPreflight = (project["reviewPreflight"] as? String) ?? ""
        }
        if project.keys.contains("reviewPreflightWhenVerification") {
            reviewPreflightVerifications = (project["reviewPreflightWhenVerification"] as? [String]) ?? []
        }
        if project.keys.contains("reviewLockWhenVerification") {
            reviewLockVerifications = (project["reviewLockWhenVerification"] as? [String]) ?? []
        }
        if project.keys.contains("slotEnvScript") {
            slotEnvScript = (project["slotEnvScript"] as? String) ?? ""
        }
        if project.keys.contains("reviewContextScript") {
            reviewContextScript = (project["reviewContextScript"] as? String) ?? ""
        }
        if let rt = project["roleTools"] as? [String: [String]] {
            plannerTools.append(contentsOf: rt["planner"] ?? [])
            reviewerTools.append(contentsOf: rt["reviewer"] ?? [])
        }
        if let tv = project["toolVars"] as? [String: Any] {
            for (k, v) in tv { toolVars[k] = "\(v)" }
        }

        var projectRules = (project["projectRules"] as? [String]) ?? []
        if projectRules.isEmpty {
            let docsDir = pRoot.appendingPathComponent("docs")
            if let items = try? fm.contentsOfDirectory(at: docsDir, includingPropertiesForKeys: nil) {
                for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    if item.lastPathComponent.hasSuffix("-rules.md") {
                        projectRules.append("docs/\(item.lastPathComponent)")
                    }
                }
            }
        }

        let qaCfg = (project["qa"] as? [String: Any]) ?? [:]
        let qaTarget = (qaCfg["target"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "your QA environment"
        let qaLanguage = (qaCfg["language"] as? String) ?? ""

        let harnessCfg = (project["harness"] as? [String: Any]) ?? [:]
        let harnessRepo = (harnessCfg["repo"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultRepo
        let harnessRef = (harnessCfg["ref"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? defaultRef

        let parallelCfg = (project["parallel"] as? [String: Any]) ?? [:]
        let rawMaxSlots = (parallelCfg["maxSlots"] as? Int) ?? 3
        let parallelMaxSlots = max(1, rawMaxSlots)
        let parallelWorktreeDir = (parallelCfg["worktreeDir"] as? String) ?? ""

        let tokenBudget = (project["tokenBudget"] as? Int) ?? 4000
        let projectName = (project["projectName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? pRoot.lastPathComponent

        return HarnessConfig(
            projectName: projectName,
            harnessRepo: harnessRepo,
            harnessRef: harnessRef,
            harnessRelDir: relHarness,
            stacks: stacks,
            stackCLIs: dedupe(stackCLIs),
            stackRules: dedupe(stackRules),
            stackAutomation: dedupe(stackAutomation),
            projectRules: dedupe(projectRules),
            sourcePaths: dedupe((project["sourcePaths"] as? [String]) ?? []),
            testPaths: dedupe((project["testPaths"] as? [String]) ?? []),
            protectedPaths: dedupe(protectedPaths),
            askPaths: dedupe(askPaths),
            deniedShellCommands: dedupe(deniedShell),
            mcpServers: mcpServers,
            agentPlugins: agentPlugins,
            prerequisites: prerequisites,
            skills: (project["skills"] as? [String]) ?? [],
            stackSkillConfigs: stackSkillConfigs,
            plannerTools: dedupe(plannerTools),
            reviewerTools: dedupe(reviewerTools),
            toolVars: toolVars,
            reviewPreflight: reviewPreflight,
            reviewPreflightWhenVerification: dedupe(reviewPreflightVerifications),
            reviewLockWhenVerification: dedupe(reviewLockVerifications),
            slotEnvScript: slotEnvScript,
            reviewContextScript: reviewContextScript,
            parallelMaxSlots: parallelMaxSlots,
            parallelWorktreeDir: parallelWorktreeDir,
            qaTarget: qaTarget,
            qaLanguage: qaLanguage,
            tokenBudget: tokenBudget,
            stackManifests: stackManifests
        )
    }

    public func verifyPaths(role: String, taskFile: String, paths: [String]) throws -> [String] {
        var bad: [String] = []
        let questions = "planning/QUESTIONS.md"
        let taskClean = taskFile.isEmpty ? "" : FileUtilities.normalizeRelativePath(taskFile)
        let executorDenied = Self.dedupe(
            Self.universalProtectedPaths + Self.universalExecutorExtraDeny + protectedPaths
        )

        for raw in paths {
            let p = FileUtilities.normalizeRelativePath(raw)
            if p.isEmpty { continue }
            switch role {
            case "planner_reviewer":
                if !Self.matchGlob(path: p, pattern: "planning/**") {
                    bad.append(p)
                }
            case "tester":
                let allowed = (p == questions)
                    || Self.matchGlob(path: p, pattern: "planning/questions/**")
                    || (!taskClean.isEmpty && p == taskClean)
                    || testPaths.contains { Self.matchGlob(path: p, pattern: $0) }
                if !allowed { bad.append(p) }
            case "executor":
                if executorDenied.contains(where: { Self.matchGlob(path: p, pattern: $0) }) {
                    bad.append(p)
                }
            case "spec_editor":
                let allowed = (p == questions)
                    || Self.matchGlob(path: p, pattern: "planning/questions/**")
                    || Self.matchGlob(path: p, pattern: "docs/spec/**")
                if !allowed { bad.append(p) }
            default:
                throw HarnessConfigError.unknownRole(role)
            }
        }
        return bad
    }

    public func expandToolVars(
        _ items: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        let regex = try! NSRegularExpression(pattern: #"\$\{([A-Za-z_][A-Za-z0-9_]*)\}"#)
        return items.map { item in
            let ns = item as NSString
            let matches = regex.matches(in: item, range: NSRange(location: 0, length: ns.length))
            var result = item
            for m in matches.reversed() {
                let name = ns.substring(with: m.range(at: 1))
                let replacement: String?
                if let envVal = environment[name], !envVal.isEmpty {
                    replacement = envVal
                } else if let tv = toolVars[name] {
                    replacement = tv
                } else {
                    replacement = nil
                }
                if let replacement, let swiftRange = Range(m.range, in: result) {
                    result.replaceSubrange(swiftRange, with: replacement)
                }
            }
            return result
        }
    }

    public func shellEnvPairs(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [(String, String)] {
        let plannerBase = ["Read", "Grep", "Glob", "Write", "Edit"] + expandToolVars(plannerTools, environment: environment)
        let reviewerBase = [
            "Read", "Grep", "Glob", "Write", "Edit",
            "Bash(git diff *)", "Bash(git log *)", "Bash(git show *)",
        ] + expandToolVars(reviewerTools, environment: environment)

        return [
            ("HARNESS_PROJECT_NAME", projectName),
            ("HARNESS_REPO", harnessRepo),
            ("HARNESS_REF", harnessRef),
            ("HARNESS_REL_DIR", harnessRelDir),
            ("HARNESS_QA_TARGET", qaTarget),
            ("HARNESS_QA_LANGUAGE", qaLanguage),
            ("HARNESS_REVIEW_PREFLIGHT", reviewPreflight),
            ("HARNESS_REVIEW_PREFLIGHT_VERIFICATIONS", reviewPreflightWhenVerification.joined(separator: " ")),
            ("HARNESS_REVIEW_LOCK_VERIFICATIONS", reviewLockWhenVerification.joined(separator: " ")),
            ("HARNESS_SLOT_ENV_SCRIPT", slotEnvScript),
            ("HARNESS_REVIEW_CONTEXT_SCRIPT", reviewContextScript),
            ("HARNESS_MAX_SLOTS", String(parallelMaxSlots)),
            ("HARNESS_WORKTREE_DIR", parallelWorktreeDir),
            ("HARNESS_TOKEN_BUDGET", String(tokenBudget)),
            ("HARNESS_STACK_RULES", stackRules.joined(separator: " ")),
            ("HARNESS_STACK_AUTOMATION", stackAutomation.joined(separator: " ")),
            ("HARNESS_PROJECT_RULES", projectRules.joined(separator: " ")),
            ("HARNESS_DEFAULT_PLANNER_TOOLS", Self.dedupe(plannerBase).joined(separator: ",")),
            ("HARNESS_DEFAULT_REVIEWER_TOOLS", Self.dedupe(reviewerBase).joined(separator: ",")),
        ]
    }

    public func toDictionary() -> [String: Any] {
        [
            "projectName": projectName,
            "harness": ["repo": harnessRepo, "ref": harnessRef],
            "harnessRelDir": harnessRelDir,
            "stacks": stacks,
            "stackCLIs": stackCLIs,
            "stackRules": stackRules,
            "stackAutomation": stackAutomation,
            "projectRules": projectRules,
            "sourcePaths": sourcePaths,
            "testPaths": testPaths,
            "protectedPaths": protectedPaths,
            "askPaths": askPaths,
            "deniedShellCommands": deniedShellCommands,
            "mcpServers": mcpServers,
            "agentPlugins": agentPlugins,
            "prerequisites": prerequisites,
            "skills": skills,
            "stackSkillConfigs": stackSkillConfigs,
            "roleTools": ["planner": plannerTools, "reviewer": reviewerTools],
            "toolVars": toolVars,
            "reviewPreflight": reviewPreflight,
            "reviewPreflightWhenVerification": reviewPreflightWhenVerification,
            "reviewLockWhenVerification": reviewLockWhenVerification,
            "slotEnvScript": slotEnvScript,
            "reviewContextScript": reviewContextScript,
            "parallel": ["maxSlots": parallelMaxSlots, "worktreeDir": parallelWorktreeDir],
            "qa": ["target": qaTarget, "language": qaLanguage],
            "tokenBudget": tokenBudget,
            "stackManifests": stackManifests,
        ]
    }
}
