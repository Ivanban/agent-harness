import Foundation

public enum Doctor {
    public static func configuredRunners(projectRoot: URL) -> [(runner: String, roles: [String])] {
        var values: [String: String] = [
            "PLANNER_RUNNER": "claude",
            "REVIEWER_RUNNER": "claude",
            "ARBITER_RUNNER": "$REVIEWER_RUNNER",
            "EXECUTOR_RUNNER": "opencode",
            "TESTER_RUNNER": "opencode",
            "ESCALATION_RUNNER": "$EXECUTOR_RUNNER",
        ]
        let envFile = projectRoot.appendingPathComponent("scripts/automation.env")
        if let text = try? String(contentsOf: envFile, encoding: .utf8) {
            let assignRegex = try! NSRegularExpression(pattern: #"^\s*([A-Z0-9_]+)\s*=\s*(.+?)\s*$"#)
            for raw in text.components(separatedBy: "\n") {
                let stripped = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
                let line = stripped.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty else { continue }
                let ns = line as NSString
                guard let m = assignRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
                let k = ns.substring(with: m.range(at: 1))
                var v = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
                if (v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'")), v.count >= 2 {
                    v = String(v.dropFirst().dropLast())
                }
                if values.keys.contains(k) {
                    values[k] = v
                }
            }
        }

        for (k, v) in values {
            if v.hasPrefix("$") {
                let ref = v.trimmingCharacters(in: CharacterSet(charactersIn: "${}"))
                values[k] = values[ref] ?? v
            }
        }

        let roleLabels: [(String, String)] = [
            ("PLANNER_RUNNER", "Planner"),
            ("REVIEWER_RUNNER", "Reviewer"),
            ("ARBITER_RUNNER", "Arbiter"),
            ("EXECUTOR_RUNNER", "Executor"),
            ("TESTER_RUNNER", "Tester"),
            ("ESCALATION_RUNNER", "Escalation"),
        ]
        var order: [String] = []
        var byRunner: [String: [String]] = [:]
        for (key, label) in roleLabels {
            let runner = values[key] ?? ""
            if byRunner[runner] == nil { order.append(runner) }
            byRunner[runner, default: []].append(label)
        }
        return order.map { ($0, byRunner[$0] ?? []) }
    }

    /// Checks whether a Claude Code plugin (e.g. `xcode-integration`) is installed by reading
    /// `<CLAUDE_CONFIG_DIR|~/.claude>/plugins/installed_plugins.json` (or `settings.json` `enabledPlugins`).
    /// Returns the installed version string (possibly empty) if installed, or `nil` if not detected.
    public static func claudePluginInstalledVersion(
        name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let configDir: URL
        if let explicit = environment["CLAUDE_CONFIG_DIR"], !explicit.isEmpty {
            configDir = URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath)
        } else if let home = environment["HOME"], !home.isEmpty {
            configDir = URL(fileURLWithPath: home).appendingPathComponent(".claude")
        } else {
            configDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude")
        }

        let installedPath = configDir.appendingPathComponent("plugins/installed_plugins.json")
        if let doc = try? HarnessConfig.loadJSONObject(at: installedPath),
           let plugins = doc["plugins"] as? [String: Any] {
            for (key, value) in plugins where key == name || key.hasPrefix("\(name)@") {
                if let entries = value as? [[String: Any]], let first = entries.first {
                    return (first["version"] as? String) ?? ""
                }
                if let entry = value as? [String: Any], !entry.isEmpty {
                    return (entry["version"] as? String) ?? ""
                }
            }
        }

        let settingsPath = configDir.appendingPathComponent("settings.json")
        if let doc = try? HarnessConfig.loadJSONObject(at: settingsPath),
           let enabled = doc["enabledPlugins"] as? [String: Any] {
            for (key, value) in enabled where key == name || key.hasPrefix("\(name)@") {
                if (value as? Bool) == true {
                    return ""
                }
            }
        }

        return nil
    }

    public static func run(
        projectRoot: URL,
        harnessDir: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Int32 {
        let cfg = try HarnessConfig.loadMerged(projectRoot: projectRoot, harnessDir: harnessDir, environment: environment)
        let fm = FileManager.default
        let color = TerminalStyle.stdoutColorEnabled(environment: environment)
        var missing = 0

        let okTag = TerminalStyle.green("ok:", enabled: color)
        let missingTag = TerminalStyle.red("MISSING:", bold: true, enabled: color)
        let noteTag = TerminalStyle.yellow("note:", enabled: color)

        let stackList = cfg.stacks.isEmpty ? "none" : cfg.stacks.joined(separator: ", ")
        print(TerminalStyle.bold("Harness doctor: \(cfg.projectName)", enabled: color) + TerminalStyle.gray(" (stacks: \(stackList))", enabled: color))

        // 0. Vendored harness provenance
        let metaURL = harnessDir.appendingPathComponent(".vendored.json")
        if fm.fileExists(atPath: metaURL.path), let meta = try? HarnessConfig.loadJSONObject(at: metaURL) {
            let commit = String("\(meta["commit"] ?? "unknown")".prefix(12))
            let ref = "\(meta["ref"] ?? "unknown")"
            var mode = (meta["local"] as? Bool) == true ? "local checkout" : "vendored"
            if (meta["dirtySource"] as? Bool) == true { mode += ", dirty source" }
            print("Harness source: \(mode) (\(ref) @ \(commit))")
        } else if fm.fileExists(atPath: harnessDir.appendingPathComponent(".git").path) {
            print("Harness source: Git submodule (consider migrating to vendored .harness via scripts/update-harness.sh)")
        }

        // 1. Core + Stack CLI prerequisites (Python and jq are no longer required!)
        print("\n" + TerminalStyle.formatSectionHeader("CLI prerequisites", color: color))
        let corePrereqs: [[String: Any]] = [
            ["name": "git", "check": "command -v git", "install": "Install Git"],
        ]
        var seen = Set<String>()
        for p in corePrereqs + cfg.prerequisites {
            guard let name = p["name"] as? String, !seen.contains(name) else { continue }
            seen.insert(name)
            let checkCmd = (p["check"] as? String) ?? "command -v \(name)"
            let ok = (try? ProcessRunner.runShell(checkCmd, cwd: projectRoot, environment: environment).succeeded) ?? false
            if ok {
                print("  \(okTag) \(name)")
            } else {
                let installHint = (p["install"] as? String) ?? "install required tool"
                print("  \(missingTag) \(name) -> \(installHint)")
                missing += 1
            }
        }

        // 2. Automation agents
        print("\n" + TerminalStyle.formatSectionHeader("Automation agent CLIs (configured in scripts/automation.env)", color: color))
        let runnerHints: [String: String] = [
            "claude": "Install Claude Code CLI (`claude`)",
            "opencode": "Install OpenCode CLI (`opencode`)",
            "agy": "Install Google Antigravity CLI (`agy`)",
            "gemini": "Install Gemini CLI (`gemini`)",
            "codex": "Install OpenAI Codex CLI (`codex`)",
        ]
        for (runner, roles) in configuredRunners(projectRoot: projectRoot) {
            let roleList = roles.joined(separator: ", ")
            if runner == "custom" {
                print("  \(okTag) custom runner configured for \(roleList) (via *_CMD / CUSTOM_AGENT_CMD)")
                continue
            }
            let found = ProcessRunner.findExecutable(runner, environment: environment) != nil
            if found {
                print("  \(okTag) \(runner) (\(roleList))")
            } else {
                let hint = runnerHints[runner] ?? "Install '\(runner)' CLI or update *_RUNNER in scripts/automation.env"
                print("  \(noteTag) \(runner) not found in PATH for \(roleList) (\(hint))")
            }
        }

        // 3. Project contract scripts
        print("\n" + TerminalStyle.formatSectionHeader("Project contract scripts", color: color))
        for rel in ["scripts/build.sh", "scripts/test.sh", "scripts/automation.env"] {
            let p = projectRoot.appendingPathComponent(rel)
            if fm.fileExists(atPath: p.path) {
                print("  \(okTag) \(rel)")
            } else {
                print("  \(missingTag) \(rel)")
                missing += 1
            }
        }
        let uiTest = projectRoot.appendingPathComponent("scripts/ui-test.sh")
        if fm.fileExists(atPath: uiTest.path) {
            if PlatformUtils.isExecutable(uiTest) {
                print("  \(okTag) scripts/ui-test.sh (optional UI test runner)")
            } else {
                print("  \(missingTag) scripts/ui-test.sh is not executable (run: chmod +x scripts/ui-test.sh)")
                missing += 1
            }
        }

        // 4. Skills
        print("\n" + TerminalStyle.formatSectionHeader("Skills (.agents/skills/)", color: color))
        if cfg.skills.isEmpty {
            print("  (none configured in harness.json)")
        } else {
            let syncHint = cfg.stackSkillConfigs.compactMap { $0["syncScript"] as? String }.first
            for skill in cfg.skills {
                let skillMD = projectRoot.appendingPathComponent(".agents/skills/\(skill)/SKILL.md")
                if fm.fileExists(atPath: skillMD.path) {
                    print("  \(okTag) \(skill)")
                } else {
                    let hint = syncHint.map { " (run: \($0))" } ?? ""
                    print("  \(missingTag) \(skill)\(hint)")
                    missing += 1
                }
            }
        }

        // 5. MCP servers
        print("\n" + TerminalStyle.formatSectionHeader("MCP servers", color: color))
        if cfg.mcpServers.isEmpty {
            print("  (none configured)")
        } else {
            let agyPluginRelDir = SyncEngine.antigravityPluginRelDir(for: cfg)
            let expectedMcpFiles = [
                ".mcp.json",
                "opencode.json",
                "\(agyPluginRelDir)/plugin.json",
                "\(agyPluginRelDir)/mcp_config.json",
                SyncEngine.codexConfigRelPath,
                SyncEngine.geminiSettingsRelPath,
            ]
            let missingMcpFiles = expectedMcpFiles.filter {
                !fm.fileExists(atPath: projectRoot.appendingPathComponent($0).path)
            }
            for name in cfg.mcpServers.keys.sorted() {
                let purpose = (cfg.mcpServers[name]?["purpose"] as? String) ?? ""
                let status = missingMcpFiles.isEmpty
                    ? TerminalStyle.green("configured", enabled: color)
                    : TerminalStyle.yellow("not synced — missing \(missingMcpFiles.joined(separator: ", ")) (run harness sync)", enabled: color)
                print("  \(status): \(name)" + (purpose.isEmpty ? "" : " — \(purpose)"))
            }
        }

        // 6. Agent plugins
        if !cfg.agentPlugins.isEmpty {
            print("\n" + TerminalStyle.formatSectionHeader("Recommended agent plugins & IDE setup", color: color))
            for plugin in cfg.agentPlugins {
                let pName = "\(plugin["name"] ?? "")"
                let agent = "\(plugin["agent"] ?? "agent")"
                let req = "\(plugin["requiredFor"] ?? "stack")"
                let inst = (plugin["install"] as? String) ?? ""
                let manual = (plugin["manualSetup"] as? String) ?? ""

                if (agent == "claude-code" || agent == "claude"),
                   let installedVer = claudePluginInstalledVersion(name: pName, environment: environment) {
                    let verLabel = installedVer.isEmpty ? agent : "\(installedVer), \(agent)"
                    print("  \(okTag) \(pName) (\(verLabel)) — for \(req)")
                    continue
                }

                if agent == "claude-code" || agent == "claude" {
                    print("  \(noteTag) \(pName) (\(agent)) not installed — for \(req)")
                } else {
                    print("  plugin: \(pName) (\(agent)) — for \(req)")
                }
                if !inst.isEmpty {
                    print("    install: \(inst)")
                }
                if !manual.isEmpty {
                    print("    manual:  \(manual)")
                }
            }
        }

        // 7. Stack SETUP.md pointers
        let setupDocs = cfg.stacks.compactMap { s -> String? in
            let p = harnessDir.appendingPathComponent("stacks/\(s)/SETUP.md")
            return fm.fileExists(atPath: p.path) ? "\(cfg.harnessRelDir)/stacks/\(s)/SETUP.md" : nil
        }
        if !setupDocs.isEmpty {
            print("\n" + TerminalStyle.formatSectionHeader("Stack setup guides", color: color))
            for doc in setupDocs { print("  \(doc)") }
        }

        print("")
        if missing > 0 {
            print(TerminalStyle.red("Doctor finished with \(missing) missing item(s).", bold: true, enabled: color))
            return 1
        }
        print(TerminalStyle.green("Doctor passed: environment is ready.", bold: true, enabled: color))
        return 0
    }
}
