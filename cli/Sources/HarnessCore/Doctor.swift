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

    public static func run(
        projectRoot: URL,
        harnessDir: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Int32 {
        let cfg = try HarnessConfig.loadMerged(projectRoot: projectRoot, harnessDir: harnessDir, environment: environment)
        let fm = FileManager.default
        var missing = 0

        let stackList = cfg.stacks.isEmpty ? "none" : cfg.stacks.joined(separator: ", ")
        print("Harness doctor: \(cfg.projectName) (stacks: \(stackList))")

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
        print("\n== CLI prerequisites")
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
                print("  ok: \(name)")
            } else {
                let installHint = (p["install"] as? String) ?? "install required tool"
                print("  MISSING: \(name) -> \(installHint)")
                missing += 1
            }
        }

        // 2. Automation agents
        print("\n== Automation agent CLIs (configured in scripts/automation.env)")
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
                print("  ok: custom runner configured for \(roleList) (via *_CMD / CUSTOM_AGENT_CMD)")
                continue
            }
            let found = ProcessRunner.findExecutable(runner, environment: environment) != nil
            if found {
                print("  ok: \(runner) (\(roleList))")
            } else {
                let hint = runnerHints[runner] ?? "Install '\(runner)' CLI or update *_RUNNER in scripts/automation.env"
                print("  note: \(runner) not found in PATH for \(roleList) (\(hint))")
            }
        }

        // 3. Project contract scripts
        print("\n== Project contract scripts")
        for rel in ["scripts/build.sh", "scripts/test.sh", "scripts/automation.env"] {
            let p = projectRoot.appendingPathComponent(rel)
            if fm.fileExists(atPath: p.path) {
                print("  ok: \(rel)")
            } else {
                print("  MISSING: \(rel)")
                missing += 1
            }
        }
        let uiTest = projectRoot.appendingPathComponent("scripts/ui-test.sh")
        if fm.fileExists(atPath: uiTest.path) {
            if PlatformUtils.isExecutable(uiTest) {
                print("  ok: scripts/ui-test.sh (optional UI test runner)")
            } else {
                print("  MISSING: scripts/ui-test.sh is not executable (run: chmod +x scripts/ui-test.sh)")
                missing += 1
            }
        }

        // 4. Skills
        print("\n== Skills (.agents/skills/)")
        if cfg.skills.isEmpty {
            print("  (none configured in harness.json)")
        } else {
            let syncHint = cfg.stackSkillConfigs.compactMap { $0["syncScript"] as? String }.first
            for skill in cfg.skills {
                let skillMD = projectRoot.appendingPathComponent(".agents/skills/\(skill)/SKILL.md")
                if fm.fileExists(atPath: skillMD.path) {
                    print("  ok: \(skill)")
                } else {
                    let hint = syncHint.map { " (run: \($0))" } ?? ""
                    print("  MISSING: \(skill)\(hint)")
                    missing += 1
                }
            }
        }

        // 5. MCP servers
        print("\n== MCP servers")
        if cfg.mcpServers.isEmpty {
            print("  (none configured)")
        } else {
            let mcpOK = fm.fileExists(atPath: projectRoot.appendingPathComponent(".mcp.json").path)
            for name in cfg.mcpServers.keys.sorted() {
                let purpose = (cfg.mcpServers[name]?["purpose"] as? String) ?? ""
                let status = mcpOK ? "configured" : "not synced (run harness sync)"
                print("  \(status): \(name)" + (purpose.isEmpty ? "" : " — \(purpose)"))
            }
        }

        // 6. Agent plugins
        if !cfg.agentPlugins.isEmpty {
            print("\n== Recommended agent plugins & IDE setup")
            for plugin in cfg.agentPlugins {
                let pName = "\(plugin["name"] ?? "")"
                let agent = "\(plugin["agent"] ?? "agent")"
                let req = "\(plugin["requiredFor"] ?? "stack")"
                print("  plugin: \(pName) (\(agent)) — for \(req)")
                if let inst = plugin["install"] as? String, !inst.isEmpty {
                    print("    install: \(inst)")
                }
                if let manual = plugin["manualSetup"] as? String, !manual.isEmpty {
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
            print("\n== Stack setup guides")
            for doc in setupDocs { print("  \(doc)") }
        }

        print("")
        if missing > 0 {
            print("Doctor finished with \(missing) missing item(s).")
            return 1
        }
        print("Doctor passed: environment is ready.")
        return 0
    }
}
