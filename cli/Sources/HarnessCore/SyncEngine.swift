import Foundation

public enum SyncEngine {
    public static let legacyAntigravityPluginRelDir = ".agents/plugins/harness"
    public static let antigravityPluginsRootRelDir = ".agents/plugins"
    public static let antigravityPluginDescription =
        "Workspace MCP servers managed by agent-harness (Designer <-> Planner bridge and configured stack/project MCPs)."
    public static let codexConfigRelPath = ".codex/config.toml"
    public static let geminiSettingsRelPath = ".gemini/settings.json"

    public static func antigravityProjectSlug(_ projectName: String) -> String {
        var out = ""
        var lastWasHyphen = false
        for scalar in projectName.lowercased().unicodeScalars {
            let isAlnum = (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
            if isAlnum {
                out.unicodeScalars.append(scalar)
                lastWasHyphen = false
            } else if !out.isEmpty && !lastWasHyphen {
                out.append("-")
                lastWasHyphen = true
            }
        }
        if out.count > 48 {
            out = String(out.prefix(48))
        }
        while out.hasSuffix("-") {
            out.removeLast()
        }
        return out.isEmpty ? "project" : out
    }

    public static func antigravityPluginName(for projectName: String) -> String {
        "harness-\(antigravityProjectSlug(projectName))"
    }

    public static func antigravityPluginRelDir(for projectName: String) -> String {
        "\(antigravityPluginsRootRelDir)/\(antigravityPluginName(for: projectName))"
    }

    public static func antigravityPluginRelDir(for cfg: HarnessConfig) -> String {
        antigravityPluginRelDir(for: cfg.projectName)
    }

    public static func toClaudePath(_ pattern: String) -> String {
        if pattern.hasPrefix("**/") || pattern.hasPrefix("/") {
            return pattern
        }
        return "/\(pattern)"
    }

    public static func toOpencodePath(_ pattern: String) -> String {
        var p = pattern
        while p.hasPrefix("/") { p.removeFirst() }
        if p.hasPrefix("**/") { p.removeFirst(3) }
        if p.hasSuffix("/**") {
            p = String(p.dropLast(2)) + "*"
        }
        return "*\(p)"
    }

    public static func renderClaudeSettings(_ cfg: HarnessConfig) throws -> String {
        let askSet = Set(cfg.askPaths)
        let denyPaths = HarnessConfig.dedupe(
            [
                ".agents/skills/**",
                ".agents/plugins/**",
                ".agents/mcp_config.json",
                ".codex/**",
                ".gemini/**",
                ".harness/**",
                "harness.json",
                "scripts/**",
                ".claude/settings.json",
                ".claude/settings.local.json",
                ".claude/automation-settings.json",
                ".claude/spec-editor-settings.json",
                "opencode.json",
                ".opencode/agents/**",
                ".mcp.json",
            ]
            + cfg.protectedPaths.filter { !askSet.contains($0) }
        )
        let denyShell = HarnessConfig.dedupe(HarnessConfig.universalDeniedShell + cfg.deniedShellCommands)
        let askPaths = HarnessConfig.dedupe(["AGENTS.md", "CLAUDE.md"] + cfg.askPaths)

        var deny = denyPaths.map { "Edit(\(toClaudePath($0)))" }
        deny.append(contentsOf: denyShell.map { "Bash(\($0))" })

        var ask = askPaths.map { "Edit(\(toClaudePath($0)))" }
        ask.append("Bash(rm *)")

        var doc: [String: Any] = [
            "permissions": [
                "deny": deny,
                "ask": ask,
            ],
        ]
        if !cfg.mcpServers.isEmpty {
            doc["enabledMcpjsonServers"] = cfg.mcpServers.keys.sorted()
        }
        return try PlatformUtils.prettyJSON(doc)
    }

    private static func automationMcpServerNames(_ cfg: HarnessConfig) -> [String] {
        cfg.mcpServers.keys.sorted().filter { name in
            guard let entry = cfg.mcpServers[name],
                  let roles = entry["roles"] as? [String],
                  !roles.isEmpty else {
                return true
            }
            return roles.contains { $0 != "designer" }
        }
    }

    public static func renderClaudeAutomationSettings(_ cfg: HarnessConfig) throws -> String {
        let denyPaths = HarnessConfig.dedupe(
            ["docs/spec/**", "docs/design/**"]
            + cfg.sourcePaths
            + [".agents/skills/**", ".agents/plugins/**", ".agents/mcp_config.json", ".codex/**", ".gemini/**", ".harness/**", "harness.json", "scripts/**"]
            + cfg.protectedPaths
            + [".claude/**", "opencode.json", ".opencode/**", ".mcp.json", "AGENTS.md", "CLAUDE.md"]
        )
        let denyShell = HarnessConfig.dedupe(HarnessConfig.universalDeniedShell + cfg.deniedShellCommands)

        var deny: [String] = []
        for p in denyPaths {
            let cp = toClaudePath(p)
            deny.append("Edit(\(cp))")
            deny.append("Write(\(cp))")
        }
        deny.append(contentsOf: denyShell.map { "Bash(\($0))" })

        var doc: [String: Any] = [
            "permissions": [
                "deny": deny,
            ],
        ]
        let autoServers = automationMcpServerNames(cfg)
        if !autoServers.isEmpty {
            doc["enabledMcpjsonServers"] = autoServers
        }
        return try PlatformUtils.prettyJSON(doc)
    }

    public static func renderClaudeSpecEditorSettings(_ cfg: HarnessConfig) throws -> String {
        var doc: [String: Any] = [
            "permissions": [
                "deny": ["Bash(*)"],
            ],
        ]
        let autoServers = automationMcpServerNames(cfg)
        if !autoServers.isEmpty {
            doc["enabledMcpjsonServers"] = autoServers
        }
        return try PlatformUtils.prettyJSON(doc)
    }

    public static func renderMcpJSON(_ cfg: HarnessConfig) throws -> String? {
        var servers: [String: Any] = [:]
        for name in cfg.mcpServers.keys.sorted() {
            if let entry = cfg.mcpServers[name], let claudeCfg = entry["claude"] {
                servers[name] = claudeCfg
            }
        }
        guard !servers.isEmpty else { return nil }
        return try PlatformUtils.prettyJSON(["mcpServers": servers])
    }

    public static func renderAntigravityPluginJSON(_ cfg: HarnessConfig) throws -> String {
        let doc: [String: Any] = [
            "name": antigravityPluginName(for: cfg.projectName),
            "displayName": "Agent Harness (\(cfg.projectName))",
            "description": antigravityPluginDescription,
        ]
        return try PlatformUtils.prettyJSON(doc)
    }

    private static func deriveAntigravityServer(fromClaude claudeCfg: [String: Any]) -> [String: Any]? {
        if let url = claudeCfg["url"] as? String, !url.isEmpty {
            var out: [String: Any] = ["url": url]
            if let headers = claudeCfg["headers"] as? [String: Any], !headers.isEmpty {
                out["headers"] = headers
            }
            return out
        }
        if let command = claudeCfg["command"] as? String, !command.isEmpty {
            var out: [String: Any] = ["command": command]
            if let args = claudeCfg["args"] as? [String] {
                out["args"] = args
            }
            if let env = claudeCfg["env"] as? [String: Any], !env.isEmpty {
                out["env"] = env
            }
            if let cwd = claudeCfg["cwd"] as? String, !cwd.isEmpty {
                out["cwd"] = cwd
            } else {
                out["cwd"] = "${PLUGIN_ROOT}/../../.."
            }
            return out
        }
        return nil
    }

    public static func renderAntigravityMcpJSON(_ cfg: HarnessConfig) throws -> String? {
        var servers: [String: Any] = [:]
        for name in cfg.mcpServers.keys.sorted() {
            guard let entry = cfg.mcpServers[name] else { continue }
            if let agyCfg = entry["antigravity"] as? [String: Any] {
                servers[name] = agyCfg
            } else if let claudeCfg = entry["claude"] as? [String: Any],
                      let derived = deriveAntigravityServer(fromClaude: claudeCfg) {
                servers[name] = derived
            }
        }
        guard !servers.isEmpty else { return nil }
        return try PlatformUtils.prettyJSON(["mcpServers": servers])
    }

    private static func tomlString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    private static func tomlKey(_ key: String) -> String {
        let isBare = !key.isEmpty && key.unicodeScalars.allSatisfy { s in
            (s.value >= 0x41 && s.value <= 0x5A) // A-Z
                || (s.value >= 0x61 && s.value <= 0x7A) // a-z
                || (s.value >= 0x30 && s.value <= 0x39) // 0-9
                || s == "_" || s == "-"
        }
        return isBare ? key : tomlString(key)
    }

    private static func tomlStringArray(_ items: [String]) -> String {
        "[" + items.map { tomlString($0) }.joined(separator: ", ") + "]"
    }

    private static func tomlInlineStringTable(_ dict: [String: Any]) -> String {
        let pairs = dict.keys.sorted().compactMap { k -> String? in
            guard let v = dict[k] else { return nil }
            return "\(tomlKey(k)) = \(tomlString("\(v)"))"
        }
        return "{ " + pairs.joined(separator: ", ") + " }"
    }

    private static func deriveCodexServer(fromClaude claudeCfg: [String: Any]) -> [String: Any]? {
        if let url = claudeCfg["url"] as? String, !url.isEmpty {
            var out: [String: Any] = ["url": url]
            if let headers = claudeCfg["headers"] as? [String: Any], !headers.isEmpty {
                out["http_headers"] = headers
            }
            return out
        }
        if let command = claudeCfg["command"] as? String, !command.isEmpty {
            var out: [String: Any] = ["command": command]
            if let args = claudeCfg["args"] as? [String] {
                out["args"] = args
            }
            if let cwd = claudeCfg["cwd"] as? String, !cwd.isEmpty {
                out["cwd"] = cwd
            }
            if let env = claudeCfg["env"] as? [String: Any], !env.isEmpty {
                out["env"] = env
            }
            return out
        }
        return nil
    }

    public static func renderCodexConfigTOML(_ cfg: HarnessConfig) -> String? {
        var blocks: [String] = []
        for name in cfg.mcpServers.keys.sorted() {
            guard let entry = cfg.mcpServers[name] else { continue }
            let spec: [String: Any]?
            if let codexCfg = entry["codex"] as? [String: Any] {
                spec = codexCfg
            } else if let claudeCfg = entry["claude"] as? [String: Any] {
                spec = deriveCodexServer(fromClaude: claudeCfg)
            } else {
                spec = nil
            }
            guard let spec else { continue }

            var lines = ["[mcp_servers.\(tomlKey(name))]"]
            if let url = spec["url"] as? String, !url.isEmpty {
                lines.append("url = \(tomlString(url))")
                if let bearer = spec["bearer_token_env_var"] as? String, !bearer.isEmpty {
                    lines.append("bearer_token_env_var = \(tomlString(bearer))")
                }
                if let headers = (spec["http_headers"] as? [String: Any]) ?? (spec["headers"] as? [String: Any]),
                   !headers.isEmpty {
                    lines.append("http_headers = \(tomlInlineStringTable(headers))")
                }
            } else if let command = spec["command"] as? String, !command.isEmpty {
                lines.append("command = \(tomlString(command))")
                if let args = spec["args"] as? [String], !args.isEmpty {
                    lines.append("args = \(tomlStringArray(args))")
                }
                if let cwd = spec["cwd"] as? String, !cwd.isEmpty {
                    lines.append("cwd = \(tomlString(cwd))")
                }
                if let envVars = spec["env_vars"] as? [String], !envVars.isEmpty {
                    lines.append("env_vars = \(tomlStringArray(envVars))")
                }
                if let env = spec["env"] as? [String: Any], !env.isEmpty {
                    lines.append("env = \(tomlInlineStringTable(env))")
                }
            } else {
                continue
            }
            blocks.append(lines.joined(separator: "\n"))
        }
        guard !blocks.isEmpty else { return nil }
        return "# Managed by \(cfg.harnessRelDir)/bin/harness sync — do not edit directly.\n\n"
            + blocks.joined(separator: "\n\n")
            + "\n"
    }

    private static func deriveGeminiServer(fromClaude claudeCfg: [String: Any]) -> [String: Any]? {
        if let httpUrl = (claudeCfg["httpUrl"] as? String) ?? (claudeCfg["url"] as? String), !httpUrl.isEmpty {
            var out: [String: Any] = ["httpUrl": httpUrl]
            if let headers = claudeCfg["headers"] as? [String: Any], !headers.isEmpty {
                out["headers"] = headers
            }
            return out
        }
        if let command = claudeCfg["command"] as? String, !command.isEmpty {
            var out: [String: Any] = ["command": command]
            if let args = claudeCfg["args"] as? [String] {
                out["args"] = args
            }
            if let env = claudeCfg["env"] as? [String: Any], !env.isEmpty {
                out["env"] = env
            }
            if let cwd = claudeCfg["cwd"] as? String, !cwd.isEmpty {
                out["cwd"] = cwd
            }
            return out
        }
        return nil
    }

    public static func renderGeminiSettingsJSON(_ cfg: HarnessConfig) throws -> String? {
        var servers: [String: Any] = [:]
        for name in cfg.mcpServers.keys.sorted() {
            guard let entry = cfg.mcpServers[name] else { continue }
            if let geminiCfg = entry["gemini"] as? [String: Any] {
                servers[name] = geminiCfg
            } else if let claudeCfg = entry["claude"] as? [String: Any],
                      let derived = deriveGeminiServer(fromClaude: claudeCfg) {
                servers[name] = derived
            }
        }
        guard !servers.isEmpty else { return nil }
        return try PlatformUtils.prettyJSON(["mcpServers": servers])
    }

    public static func renderOpencodeJSON(_ cfg: HarnessConfig) throws -> String {
        var doc: [String: Any] = [
            "$schema": "https://opencode.ai/config.json",
        ]
        var ocServers: [String: Any] = [:]
        for name in cfg.mcpServers.keys.sorted() {
            if let entry = cfg.mcpServers[name], let ocCfg = entry["opencode"] {
                ocServers[name] = ocCfg
            }
        }
        if !ocServers.isEmpty {
            doc["mcp"] = ["servers": ocServers]
        }

        let askSet = Set(cfg.askPaths)
        let denyPaths = HarnessConfig.dedupe(
            ["docs/spec/**", "docs/design/**", ".agents/skills/**", ".agents/plugins/**", ".agents/mcp_config.json", ".codex/**", ".gemini/**", ".harness/**", "harness.json", "scripts/**"]
            + cfg.protectedPaths.filter { !askSet.contains($0) }
            + [
                ".claude/settings.json",
                ".claude/settings.local.json",
                ".claude/automation-settings.json",
                ".claude/spec-editor-settings.json",
                "opencode.json",
                ".opencode/agents/**",
                ".mcp.json",
            ]
        )
        let askPaths = HarnessConfig.dedupe(["AGENTS.md", "CLAUDE.md"] + cfg.askPaths)
        let denyShell = HarnessConfig.dedupe(HarnessConfig.universalDeniedShell + cfg.deniedShellCommands)

        var perms: [[String: String]] = []
        for p in denyPaths {
            perms.append(["action": "edit", "resource": toOpencodePath(p), "effect": "deny"])
        }
        for p in askPaths {
            perms.append(["action": "edit", "resource": toOpencodePath(p), "effect": "ask"])
        }
        for cmd in denyShell {
            perms.append(["action": "shell", "resource": cmd, "effect": "deny"])
        }
        perms.append(["action": "shell", "resource": "rm *", "effect": "ask"])

        doc["permissions"] = perms
        return try PlatformUtils.prettyJSON(doc)
    }

    private static func formatRulesPhrase(_ cfg: HarnessConfig) -> String {
        let allRules = cfg.stackRules + cfg.projectRules
        if allRules.isEmpty { return "any project rules in `docs/`" }
        return allRules.map { "`\($0)`" }.joined(separator: ", ")
    }

    public static func renderOpencodeExecutor(_ cfg: HarnessConfig) -> String {
        let extraDeny = HarnessConfig.dedupe(
            ["AGENTS.md", "CLAUDE.md"]
            + cfg.askPaths
            + ["planning/run/**", "planning/tasks/done/**", "planning/plans/**", "planning/feedback/**"]
        )
        var lines = [
            "---",
            "description: Implements one task file in an automated run (AGENTS.md)",
            "mode: primary",
            "steps: 80",
            "permissions:",
        ]
        for p in extraDeny {
            lines.append(contentsOf: [
                "  - action: edit",
                "    resource: \"\(toOpencodePath(p))\"",
                "    effect: deny",
            ])
        }
        lines.append(contentsOf: [
            "  - action: shell",
            "    resource: \"rm *\"",
            "    effect: allow",
            "  - action: shell",
            "    resource: \"rm -r*\"",
            "    effect: deny",
            "  - action: shell",
            "    resource: \"git log*\"",
            "    effect: deny",
            "  - action: shell",
            "    resource: \"git show*\"",
            "    effect: deny",
            "---",
            "",
            "You are the Executor of the \(cfg.projectName) project, in an automated run with no developer available.",
            "Follow `AGENTS.md`, the stack and project rules (\(formatRulesPhrase(cfg))), and the section \"Executor and Tester\" in `\(cfg.harnessRelDir)/core/docs/AUTOMATION.md`.",
            "The prompt names the task file. Implement only that task.",
            "",
        ])
        return lines.joined(separator: "\n")
    }

    public static func renderOpencodeTester(_ cfg: HarnessConfig) -> String {
        let allowPaths = cfg.testPaths + [
            "planning/tasks/pending/**",
            "planning/QUESTIONS.md",
            "planning/questions/**",
        ]
        var lines = [
            "---",
            "description: Writes the tests of one test task in an automated run (the script runs them)",
            "mode: primary",
            "steps: 60",
            "permissions:",
            "  - action: edit",
            "    resource: \"*\"",
            "    effect: deny",
        ]
        for p in allowPaths {
            lines.append(contentsOf: [
                "  - action: edit",
                "    resource: \"\(toOpencodePath(p))\"",
                "    effect: allow",
            ])
        }
        lines.append(contentsOf: [
            "  - action: shell",
            "    resource: \"*scripts/test.sh*\"",
            "    effect: deny",
            "  - action: shell",
            "    resource: \"*scripts/ui-test.sh*\"",
            "    effect: deny",
            "  - action: shell",
            "    resource: \"*scripts/check.sh*\"",
            "    effect: deny",
            "  - action: shell",
            "    resource: \"*scripts/test.sh --build-only*\"",
            "    effect: allow",
            "  - action: shell",
            "    resource: \"*scripts/ui-test.sh --build-only*\"",
            "    effect: allow",
            "  - action: shell",
            "    resource: \"git log*\"",
            "    effect: deny",
            "  - action: shell",
            "    resource: \"git show*\"",
            "    effect: deny",
            "---",
            "",
            "You are the Tester of the \(cfg.projectName) project, in an automated run with no developer available.",
            "Follow `AGENTS.md`, the stack and project rules (\(formatRulesPhrase(cfg))), and the section \"Executor and Tester\" in `\(cfg.harnessRelDir)/core/docs/AUTOMATION.md`.",
            "The prompt names the task file. Never change production code outside the test paths listed in `Files`.",
            "",
            "Tester rules:",
            "- Derive all expected values, behaviors, and assertions strictly from the spec (worked examples and quoted rules).",
            "- For unit test tasks (`Verification: unit`): read public declarations and doc comments only, never function bodies.",
            "- For UI test tasks (`Verification: ui-test`): you may read view/UI files to inspect accessibility/test identifiers and UI control structure (element types, containers, hierarchy) so you can write accurate UI queries directly without exploratory probe tests; still derive all expected behaviors and assertions strictly from the spec (never read business-logic implementation bodies).",
            "- Edit only test paths listed in `Files`.",
            "- Never run tests. Before the handover only check that they compile: `scripts/test.sh --build-only` for unit tests, `scripts/ui-test.sh --build-only` for UI tests (or `scripts/test.sh --build-only` when `ui-test.sh` has no such option). The script runs them after the handover and gives you the log if any fail.",
            "- After a failure: fix a wrong test, but never alter expected values to match buggy code: mark code defects using the stack's known-issue mechanism + the spec rule (`<spec>/<ID>`) and report them in the handover. For spec bugs, log them in `planning/QUESTIONS.md` (`AGENTS.md`, Specs are truth).",
            "- Hand over: the tests written and the spec rule (`<spec>/<ID>`) each covers, the compile result, and any marked defects. No pass/fail counts.",
            "",
        ])
        return lines.joined(separator: "\n")
    }

    public static func renderHarnessSubcommandWrapper(relHarness: String, subcommand: String) -> String {
        """
        #!/bin/sh
        # Managed by \(relHarness)/bin/harness sync — do not edit directly.
        set -eu
        export HARNESS_PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
        exec "$HARNESS_PROJECT_ROOT/\(relHarness)/bin/harness" \(subcommand) "$@"

        """
    }

    public static func sync(
        projectRoot: URL,
        harnessDir: URL,
        checkOnly: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Int32 {
        let cfg = try HarnessConfig.loadMerged(projectRoot: projectRoot, harnessDir: harnessDir, environment: environment)
        var drifted: [String] = []

        let agentsMD = try String(contentsOf: harnessDir.appendingPathComponent("core/AGENTS.md"), encoding: .utf8)
        let claudeMD = try String(contentsOf: harnessDir.appendingPathComponent("core/CLAUDE.md"), encoding: .utf8)

        try syncFile(projectRoot.appendingPathComponent("AGENTS.md"), content: agentsMD, executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        try syncFile(projectRoot.appendingPathComponent("CLAUDE.md"), content: claudeMD, executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        try syncFile(projectRoot.appendingPathComponent(".claude/settings.json"), content: try renderClaudeSettings(cfg), executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        try syncFile(projectRoot.appendingPathComponent(".claude/automation-settings.json"), content: try renderClaudeAutomationSettings(cfg), executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        try syncFile(projectRoot.appendingPathComponent(".claude/spec-editor-settings.json"), content: try renderClaudeSpecEditorSettings(cfg), executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)

        if let mcp = try renderMcpJSON(cfg) {
            try syncFile(projectRoot.appendingPathComponent(".mcp.json"), content: mcp, executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        }

        let agyPluginName = antigravityPluginName(for: cfg.projectName)
        let agyPluginRelDir = antigravityPluginRelDir(for: cfg)
        let agyPluginDir = projectRoot.appendingPathComponent(agyPluginRelDir)
        let agyPluginJSON = agyPluginDir.appendingPathComponent("plugin.json")
        let agyMcpJSON = agyPluginDir.appendingPathComponent("mcp_config.json")
        if let agyMcp = try renderAntigravityMcpJSON(cfg) {
            try syncFile(agyPluginJSON, content: try renderAntigravityPluginJSON(cfg), executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
            try syncFile(agyMcpJSON, content: agyMcp, executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        } else {
            try cleanupStaleAntigravityPluginDir(
                agyPluginDir,
                reason: "all MCP servers disabled",
                checkOnly: checkOnly,
                drifted: &drifted,
                root: projectRoot
            )
        }

        // Remove legacy un-namespaced `.agents/plugins/harness/` directory on upgrade.
        let legacyAgyDir = projectRoot.appendingPathComponent(legacyAntigravityPluginRelDir)
        try cleanupStaleAntigravityPluginDir(
            legacyAgyDir,
            reason: "legacy un-namespaced Antigravity plugin; replaced by \(agyPluginRelDir)",
            checkOnly: checkOnly,
            drifted: &drifted,
            root: projectRoot
        )

        // Remove stale harness-managed `.agents/plugins/harness-<oldslug>/` directories if projectName changed.
        let pluginsRoot = projectRoot.appendingPathComponent(antigravityPluginsRootRelDir)
        if let entries = try? FileManager.default.contentsOfDirectory(at: pluginsRoot, includingPropertiesForKeys: nil) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = entry.lastPathComponent
                guard name.hasPrefix("harness-"), name != agyPluginName else { continue }
                let manifestURL = entry.appendingPathComponent("plugin.json")
                guard let doc = try? HarnessConfig.loadJSONObject(at: manifestURL),
                      (doc["description"] as? String) == antigravityPluginDescription else {
                    continue
                }
                try cleanupStaleAntigravityPluginDir(
                    entry,
                    reason: "stale Antigravity plugin for previous projectName; replaced by \(agyPluginRelDir)",
                    checkOnly: checkOnly,
                    drifted: &drifted,
                    root: projectRoot
                )
            }
        }

        let codexConfigURL = projectRoot.appendingPathComponent(codexConfigRelPath)
        if let codexTOML = renderCodexConfigTOML(cfg) {
            try syncFile(codexConfigURL, content: codexTOML, executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        } else {
            try removeStaleManagedFile(codexConfigURL, reason: "all MCP servers disabled", checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        }

        let geminiSettingsURL = projectRoot.appendingPathComponent(geminiSettingsRelPath)
        if let geminiJSON = try renderGeminiSettingsJSON(cfg) {
            try syncFile(geminiSettingsURL, content: geminiJSON, executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        } else {
            try removeStaleManagedFile(geminiSettingsURL, reason: "all MCP servers disabled", checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        }

        try syncFile(projectRoot.appendingPathComponent("opencode.json"), content: try renderOpencodeJSON(cfg), executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        try syncFile(projectRoot.appendingPathComponent(".opencode/agents/executor.md"), content: renderOpencodeExecutor(cfg), executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
        try syncFile(projectRoot.appendingPathComponent(".opencode/agents/tester.md"), content: renderOpencodeTester(cfg), executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)

        let wrappers: [(file: String, subcommand: String)] = [
            ("run-plan.sh", "run-plan"),
            ("check.sh", "check"),
            ("follow-log.sh", "follow-log"),
            ("clean-run.sh", "clean-run"),
            ("update-harness.sh", "update"),
        ]
        for w in wrappers {
            try syncFile(
                projectRoot.appendingPathComponent("scripts/\(w.file)"),
                content: renderHarnessSubcommandWrapper(relHarness: cfg.harnessRelDir, subcommand: w.subcommand),
                executable: true,
                checkOnly: checkOnly,
                drifted: &drifted,
                root: projectRoot
            )
        }

        try syncCoreSkills(harnessDir: harnessDir, projectRoot: projectRoot, checkOnly: checkOnly, drifted: &drifted)
        try syncBundledSkills(cfg: cfg, harnessDir: harnessDir, projectRoot: projectRoot, checkOnly: checkOnly, drifted: &drifted)
        if !(try ensureClaudeSkillsSymlink(projectRoot: projectRoot, checkOnly: checkOnly, drifted: &drifted)) {
            return 1
        }

        if checkOnly {
            if !drifted.isEmpty {
                PlatformUtils.writeStderr("error: harness-managed files are out of sync:\n")
                for item in drifted {
                    PlatformUtils.writeStderr("  - \(item)\n")
                }
                PlatformUtils.writeStderr("Run: \(cfg.harnessRelDir)/bin/harness sync\n")
                return 1
            }
            print("ok: harness-managed files are in sync")
        }
        return 0
    }

    private static func syncFile(
        _ path: URL,
        content: String,
        executable: Bool,
        checkOnly: Bool,
        drifted: inout [String],
        root: URL
    ) throws {
        let fm = FileManager.default
        let rel = FileUtilities.relativePath(from: root, to: path)
        let isLink = PlatformUtils.isSymlink(path)
        let exists = !isLink && fm.fileExists(atPath: path.path)
        let existing = exists ? (try? String(contentsOf: path, encoding: .utf8)) : nil
        let modeOK = !executable || (exists && PlatformUtils.isExecutable(path))

        if existing == content && modeOK {
            return
        }
        if checkOnly {
            drifted.append(rel)
            return
        }
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if isLink {
            try fm.removeItem(at: path)
        }
        try content.write(to: path, atomically: true, encoding: .utf8)
        if executable {
            try PlatformUtils.setExecutable(path)
        }
        print("synced: \(rel)")
    }

    private static func cleanupStaleAntigravityPluginDir(
        _ dir: URL,
        reason: String,
        checkOnly: Bool,
        drifted: inout [String],
        root: URL
    ) throws {
        let fm = FileManager.default
        let staleFiles = [
            dir.appendingPathComponent("plugin.json"),
            dir.appendingPathComponent("mcp_config.json"),
        ]
        var sawManagedFile = false
        for stale in staleFiles {
            if fm.fileExists(atPath: stale.path) || PlatformUtils.isSymlink(stale) {
                sawManagedFile = true
                let rel = FileUtilities.relativePath(from: root, to: stale)
                if checkOnly {
                    drifted.append("\(rel) (stale; \(reason))")
                } else {
                    try fm.removeItem(at: stale)
                    print("removed: \(rel)")
                }
            }
        }
        if !checkOnly {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
               let remaining = try? fm.contentsOfDirectory(atPath: dir.path),
               remaining.isEmpty {
                try? fm.removeItem(at: dir)
                if !sawManagedFile {
                    let rel = FileUtilities.relativePath(from: root, to: dir)
                    print("removed: \(rel)")
                }
            }
        }
    }

    private static func removeStaleManagedFile(
        _ path: URL,
        reason: String,
        checkOnly: Bool,
        drifted: inout [String],
        root: URL
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path.path) || PlatformUtils.isSymlink(path) else { return }
        let rel = FileUtilities.relativePath(from: root, to: path)
        if checkOnly {
            drifted.append("\(rel) (stale; \(reason))")
        } else {
            try fm.removeItem(at: path)
            print("removed: \(rel)")
        }
    }

    private static func syncCoreSkills(
        harnessDir: URL,
        projectRoot: URL,
        checkOnly: Bool,
        drifted: inout [String]
    ) throws {
        let fm = FileManager.default
        let coreSkillsDir = harnessDir.appendingPathComponent("core/skills")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: coreSkillsDir.path, isDirectory: &isDir), isDir.boolValue else { return }
        let entries = ((try? fm.contentsOfDirectory(at: coreSkillsDir, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for skillDir in entries {
            var sIsDir: ObjCBool = false
            guard fm.fileExists(atPath: skillDir.path, isDirectory: &sIsDir), sIsDir.boolValue else { continue }
            let dst = projectRoot.appendingPathComponent(".agents/skills/\(skillDir.lastPathComponent)")
            for srcFile in FileUtilities.walkFiles(roots: [skillDir], skipDirNames: []) {
                let relSub = FileUtilities.relativePath(from: skillDir, to: srcFile)
                let content = try String(contentsOf: srcFile, encoding: .utf8)
                try syncFile(dst.appendingPathComponent(relSub), content: content, executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
            }
        }
    }

    private static func syncBundledSkills(
        cfg: HarnessConfig,
        harnessDir: URL,
        projectRoot: URL,
        checkOnly: Bool,
        drifted: inout [String]
    ) throws {
        let fm = FileManager.default
        let enabled = Set(cfg.skills)
        for sc in cfg.stackSkillConfigs {
            guard (sc["strategy"] as? String) == "bundled",
                  let stack = sc["stack"] as? String else { continue }
            let stackSkillsDir = harnessDir.appendingPathComponent("stacks/\(stack)/skills")
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: stackSkillsDir.path, isDirectory: &isDir), isDir.boolValue else { continue }

            let rec = ((sc["recommended"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
            let opt = ((sc["optional"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
            for skillName in rec + opt {
                if !enabled.isEmpty && !enabled.contains(skillName) { continue }
                let src = stackSkillsDir.appendingPathComponent(skillName)
                var sIsDir: ObjCBool = false
                guard fm.fileExists(atPath: src.path, isDirectory: &sIsDir), sIsDir.boolValue else { continue }
                let dst = projectRoot.appendingPathComponent(".agents/skills/\(skillName)")
                for srcFile in FileUtilities.walkFiles(roots: [src], skipDirNames: []) {
                    let relSub = FileUtilities.relativePath(from: src, to: srcFile)
                    let content = try String(contentsOf: srcFile, encoding: .utf8)
                    try syncFile(dst.appendingPathComponent(relSub), content: content, executable: false, checkOnly: checkOnly, drifted: &drifted, root: projectRoot)
                }
            }
        }
    }

    private static func symlinkPointsInto(linkPath: URL, targetDir: URL) -> Bool {
        guard let rawTarget = PlatformUtils.readSymlink(linkPath) else { return false }
        let resolvedDir = targetDir.standardizedFileURL.resolvingSymlinksInPath().path
        let candidate = URL(fileURLWithPath: rawTarget, relativeTo: linkPath.deletingLastPathComponent())
            .standardizedFileURL.resolvingSymlinksInPath().path
        return candidate == resolvedDir || candidate.hasPrefix(resolvedDir + "/")
    }

    private static func pathsIdentical(_ a: URL, _ b: URL) -> Bool {
        let fm = FileManager.default
        if PlatformUtils.isSymlink(a) || PlatformUtils.isSymlink(b) {
            return PlatformUtils.isSymlink(a) && PlatformUtils.isSymlink(b)
                && PlatformUtils.readSymlink(a) == PlatformUtils.readSymlink(b)
        }
        var aDir: ObjCBool = false, bDir: ObjCBool = false
        guard fm.fileExists(atPath: a.path, isDirectory: &aDir),
              fm.fileExists(atPath: b.path, isDirectory: &bDir) else { return false }
        if !aDir.boolValue && !bDir.boolValue {
            return (try? Data(contentsOf: a)) == (try? Data(contentsOf: b))
        }
        if aDir.boolValue && bDir.boolValue {
            let aItems = ((try? fm.contentsOfDirectory(atPath: a.path)) ?? []).sorted()
            let bItems = ((try? fm.contentsOfDirectory(atPath: b.path)) ?? []).sorted()
            guard aItems == bItems else { return false }
            return aItems.allSatisfy { pathsIdentical(a.appendingPathComponent($0), b.appendingPathComponent($0)) }
        }
        return false
    }

    private static func ensureClaudeSkillsSymlink(
        projectRoot: URL,
        checkOnly: Bool,
        drifted: inout [String]
    ) throws -> Bool {
        let fm = FileManager.default
        let agentsSkills = projectRoot.appendingPathComponent(".agents/skills")
        let link = projectRoot.appendingPathComponent(".claude/skills")
        let target = "../.agents/skills"

        var agentsIsDir: ObjCBool = false
        let hasAgentsDir = fm.fileExists(atPath: agentsSkills.path, isDirectory: &agentsIsDir) && agentsIsDir.boolValue

        let linkIsSymlink = PlatformUtils.isSymlink(link)
        var linkIsDir: ObjCBool = false
        let linkExists = fm.fileExists(atPath: link.path, isDirectory: &linkIsDir)
        let hasRealClaudeDir = !linkIsSymlink && linkExists && linkIsDir.boolValue

        if !hasAgentsDir && !hasRealClaudeDir {
            return true
        }
        if hasAgentsDir && linkIsSymlink && PlatformUtils.readSymlink(link) == target {
            return true
        }
        if checkOnly {
            drifted.append(".claude/skills (symlink -> ../.agents/skills)")
            return true
        }
        if !linkIsSymlink && linkExists && !linkIsDir.boolValue {
            PlatformUtils.writeStderr("error: .claude/skills is a regular file; move or remove it manually before symlinking to ../.agents/skills\n")
            return false
        }

        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)

        if hasRealClaudeDir {
            if !fm.fileExists(atPath: agentsSkills.path) && !PlatformUtils.isSymlink(agentsSkills) {
                try fm.createDirectory(at: agentsSkills.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: link, to: agentsSkills)
                print("migrate: .claude/skills -> .agents/skills")
                try PlatformUtils.createSymlink(at: link, destination: target)
                print("synced: .claude/skills -> ../.agents/skills")
                return true
            }
            if !hasAgentsDir {
                PlatformUtils.writeStderr("error: .agents/skills exists but is not a directory; resolve manually before syncing .claude/skills\n")
                return false
            }

            var toRemove: [URL] = []
            var toMove: [(URL, URL)] = []
            var conflicts: [String] = []

            let children = ((try? fm.contentsOfDirectory(at: link, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for child in children {
                let name = child.lastPathComponent
                if name == ".DS_Store" && !PlatformUtils.isSymlink(child) {
                    toRemove.append(child)
                    continue
                }
                let dst = agentsSkills.appendingPathComponent(name)
                let dstExists = fm.fileExists(atPath: dst.path) || PlatformUtils.isSymlink(dst)
                if PlatformUtils.isSymlink(child) {
                    if symlinkPointsInto(linkPath: child, targetDir: agentsSkills) {
                        toRemove.append(child)
                    } else if !dstExists {
                        toMove.append((child, dst))
                    } else if PlatformUtils.isSymlink(dst) && PlatformUtils.readSymlink(dst) == PlatformUtils.readSymlink(child) {
                        toRemove.append(child)
                    } else {
                        conflicts.append(".claude/skills/\(name) (symlink -> \(PlatformUtils.readSymlink(child) ?? "")) conflicts with .agents/skills/\(name)")
                    }
                } else {
                    if !dstExists {
                        toMove.append((child, dst))
                    } else if pathsIdentical(child, dst) {
                        toRemove.append(child)
                    } else {
                        conflicts.append(".claude/skills/\(name) differs from .agents/skills/\(name)")
                    }
                }
            }

            if !conflicts.isEmpty {
                PlatformUtils.writeStderr("error: cannot replace .claude/skills with symlink -> ../.agents/skills due to conflicting skill(s):\n")
                for msg in conflicts { PlatformUtils.writeStderr("  - \(msg)\n") }
                PlatformUtils.writeStderr("Resolve the conflict manually (merge into .agents/skills/ and remove the duplicate from .claude/skills/), then re-run harness sync.\n")
                return false
            }

            for (child, dst) in toMove {
                try fm.moveItem(at: child, to: dst)
                print("migrate: .claude/skills/\(child.lastPathComponent) -> .agents/skills/\(child.lastPathComponent)")
            }
            for child in toRemove {
                try fm.removeItem(at: child)
            }
            try fm.removeItem(at: link)
        } else if linkIsSymlink {
            try fm.removeItem(at: link)
        }

        try PlatformUtils.createSymlink(at: link, destination: target)
        print("synced: .claude/skills -> ../.agents/skills")
        return true
    }
}
