import Foundation

public enum InitManager {
    public struct Options: Sendable {
        public var stack: String = "none"
        public var projectName: String?
        public var repo: String = HarnessConfig.defaultRepo
        public var ref: String = HarnessConfig.defaultRef
        public var pin: Bool = false
        public var harnessDir: URL
        public var projectRoot: URL

        public init(
            stack: String = "none",
            projectName: String? = nil,
            repo: String = HarnessConfig.defaultRepo,
            ref: String = HarnessConfig.defaultRef,
            pin: Bool = false,
            harnessDir: URL,
            projectRoot: URL
        ) {
            self.stack = stack
            self.projectName = projectName
            self.repo = repo
            self.ref = ref
            self.pin = pin
            self.harnessDir = harnessDir
            self.projectRoot = projectRoot
        }
    }

    public static func run(options: Options) throws -> Int32 {
        let fm = FileManager.default
        let projectRoot = options.projectRoot.standardizedFileURL.resolvingSymlinksInPath()
        try fm.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        let harnessDir = options.harnessDir.standardizedFileURL.resolvingSymlinksInPath()
        let stack = options.stack
        let projectName = (options.projectName?.isEmpty == false ? options.projectName! : projectRoot.lastPathComponent)

        if stack != "none" {
            let stackJSON = harnessDir.appendingPathComponent("stacks/\(stack)/stack.json")
            if !fm.fileExists(atPath: stackJSON.path) {
                PlatformUtils.writeStderr("error: unknown stack '\(stack)'. Available stacks:\n")
                let stacksRoot = harnessDir.appendingPathComponent("stacks")
                if let dirs = try? fm.contentsOfDirectory(at: stacksRoot, includingPropertiesForKeys: nil) {
                    for d in dirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        if fm.fileExists(atPath: d.appendingPathComponent("stack.json").path) {
                            PlatformUtils.writeStderr("  - \(d.lastPathComponent)\n")
                        }
                    }
                }
                return 1
            }
        }

        func copyIfMissing(src: URL, dstRel: String, executable: Bool) throws {
            let dst = projectRoot.appendingPathComponent(dstRel)
            if fm.fileExists(atPath: dst.path) || PlatformUtils.isSymlink(dst) {
                print("keep:   \(dstRel) (already exists)")
                return
            }
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: src, to: dst)
            if executable { try PlatformUtils.setExecutable(dst) }
            print("create: \(dstRel)")
        }

        let harnessDest = projectRoot.appendingPathComponent(".harness")
        let firstAdoption = !fm.fileExists(atPath: harnessDest.path) && !PlatformUtils.isSymlink(harnessDest)

        var rulesPath = "docs/project-rules.md"
        if stack != "none",
           let sm = try? HarnessConfig.loadJSONObject(at: harnessDir.appendingPathComponent("stacks/\(stack)/stack.json")),
           let dp = sm["defaultProjectRules"] as? String, !dp.isEmpty {
            rulesPath = dp
        }

        for dirRel in [
            "docs/spec", "planning/tasks/pending", "planning/tasks/done",
            "planning/qa", "planning/reviews", "scripts",
        ] {
            try fm.createDirectory(at: projectRoot.appendingPathComponent(dirRel), withIntermediateDirectories: true)
        }

        // 1. harness.json
        let manifestURL = projectRoot.appendingPathComponent("harness.json")
        if fm.fileExists(atPath: manifestURL.path) {
            print("keep:   harness.json (already exists)")
        } else {
            let templateURL = harnessDir.appendingPathComponent("stacks/\(stack)/templates/harness.json")
            if stack != "none" && fm.fileExists(atPath: templateURL.path) {
                let raw = try String(contentsOf: templateURL, encoding: .utf8)
                    .replacingOccurrences(of: "__PROJECT_NAME__", with: projectName)
                try raw.write(to: manifestURL, atomically: true, encoding: .utf8)
                print("create: harness.json (from stack '\(stack)')")
            } else {
                let starter: [String: Any] = [
                    "schemaVersion": 1,
                    "projectName": projectName,
                    "harness": ["repo": options.repo, "ref": options.ref],
                    "stacks": [] as [String],
                    "projectRules": [rulesPath],
                    "sourcePaths": ["src/**"],
                    "testPaths": ["tests/**"],
                    "protectedPaths": [] as [String],
                    "askPaths": [] as [String],
                    "deniedShellCommands": [] as [String],
                    "skills": [] as [String],
                    "qa": ["target": "your QA environment"],
                ]
                try PlatformUtils.prettyJSON(starter, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)
                print("create: harness.json")
            }

            var data = try HarnessConfig.loadJSONObject(at: manifestURL)
            var hCfg = (data["harness"] as? [String: Any]) ?? [:]
            hCfg["repo"] = options.repo
            hCfg["ref"] = options.ref
            data["harness"] = hCfg

            var rules = (data["projectRules"] as? [String]) ?? []
            if !rulesPath.isEmpty && !rules.contains(rulesPath) {
                rules.append(rulesPath)
            }
            data["projectRules"] = rules

            var discovered = Set<String>()
            for relDir in [".agents/skills", ".claude/skills"] {
                let sdir = projectRoot.appendingPathComponent(relDir)
                if let entries = try? fm.contentsOfDirectory(at: sdir, includingPropertiesForKeys: nil) {
                    for entry in entries {
                        if fm.fileExists(atPath: entry.appendingPathComponent("SKILL.md").path) {
                            discovered.insert(entry.lastPathComponent)
                        }
                    }
                }
            }
            let existingSkills = (data["skills"] as? [String]) ?? []
            let addedSkills = discovered.sorted().filter { !existingSkills.contains($0) }
            if !addedSkills.isEmpty {
                data["skills"] = existingSkills + addedSkills
                print("register: skills in harness.json (\(addedSkills.joined(separator: ", ")))")
            }
            try PlatformUtils.prettyJSON(data, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)
        }

        // 2. Core templates
        try copyIfMissing(src: harnessDir.appendingPathComponent("core/templates/QUESTIONS.md"), dstRel: "planning/QUESTIONS.md", executable: false)
        try copyIfMissing(src: harnessDir.appendingPathComponent("core/templates/automation.env"), dstRel: "scripts/automation.env", executable: false)

        // 3. Project rules (preserve pre-existing AGENTS.md / CLAUDE.md)
        let coreAgents = try String(contentsOf: harnessDir.appendingPathComponent("core/AGENTS.md"), encoding: .utf8)
        let coreClaude = try String(contentsOf: harnessDir.appendingPathComponent("core/CLAUDE.md"), encoding: .utf8)
        let agentsFile = projectRoot.appendingPathComponent("AGENTS.md")
        let claudeFile = projectRoot.appendingPathComponent("CLAUDE.md")

        var hasCustomAgents = false
        var agentsContent = ""
        if fm.fileExists(atPath: agentsFile.path), let txt = try? String(contentsOf: agentsFile, encoding: .utf8),
           txt != coreAgents, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hasCustomAgents = true
            agentsContent = txt
        }

        var hasCustomClaude = false
        var claudeContent = ""
        if fm.fileExists(atPath: claudeFile.path) {
            let sameAsAgents = fm.fileExists(atPath: agentsFile.path)
                && claudeFile.resolvingSymlinksInPath() == agentsFile.resolvingSymlinksInPath()
            if !sameAsAgents, let txt = try? String(contentsOf: claudeFile, encoding: .utf8),
               txt != coreClaude,
               !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               txt.trimmingCharacters(in: .whitespacesAndNewlines) != "@AGENTS.md" {
                hasCustomClaude = true
                claudeContent = txt
            }
        }

        func ensureRulesInManifest() throws {
            guard fm.fileExists(atPath: manifestURL.path) else { return }
            var data = try HarnessConfig.loadJSONObject(at: manifestURL)
            var rules = (data["projectRules"] as? [String]) ?? []
            if !rules.contains(rulesPath) {
                rules.append(rulesPath)
                data["projectRules"] = rules
                try PlatformUtils.prettyJSON(data, sortedKeys: false).write(to: manifestURL, atomically: true, encoding: .utf8)
            }
        }

        let rulesFile = projectRoot.appendingPathComponent(rulesPath)
        var migratedInstructions = false
        var backedUpInstructions: [String] = []

        if !fm.fileExists(atPath: rulesFile.path) {
            try fm.createDirectory(at: rulesFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            if hasCustomAgents || hasCustomClaude {
                let header = """
                # \(projectName) project rules

                Project-specific stack rules, source layout, and conventions for \(projectName). Read alongside `AGENTS.md` (and any active stack rules in `.harness/stacks/`) on every task. On a conflict with `docs/spec/`, the spec wins: log it in `planning/QUESTIONS.md`.

                """
                var sections = [header]
                var migratedSources: [String] = []
                if hasCustomAgents && hasCustomClaude && agentsContent.trimmingCharacters(in: .whitespacesAndNewlines) == claudeContent.trimmingCharacters(in: .whitespacesAndNewlines) {
                    sections.append("## Migrated from AGENTS.md / CLAUDE.md\n\n\(agentsContent.trimmingCharacters(in: .whitespacesAndNewlines))\n")
                    migratedSources.append(contentsOf: ["AGENTS.md", "CLAUDE.md"])
                } else {
                    if hasCustomAgents {
                        sections.append("## Migrated from AGENTS.md\n\n\(agentsContent.trimmingCharacters(in: .whitespacesAndNewlines))\n")
                        migratedSources.append("AGENTS.md")
                    }
                    if hasCustomClaude {
                        sections.append("## Migrated from CLAUDE.md\n\n\(claudeContent.trimmingCharacters(in: .whitespacesAndNewlines))\n")
                        migratedSources.append("CLAUDE.md")
                    }
                }
                try sections.joined(separator: "\n---\n\n").write(to: rulesFile, atomically: true, encoding: .utf8)
                for src in migratedSources { print("migrate: \(src) -> \(rulesPath)") }
                migratedInstructions = true
                try ensureRulesInManifest()
            } else {
                let starter = """
                # \(projectName) project rules

                Project-specific stack rules, source layout, and conventions for \(projectName). Read alongside `AGENTS.md` (and any active stack rules in `.harness/stacks/`) on every task. On a conflict with `docs/spec/`, the spec wins: log it in `planning/QUESTIONS.md`.

                ## Build and test

                - `scripts/build.sh`: builds the project and runs static checks/linters.
                - `scripts/test.sh`: runs unit tests (supports `--build-only` if your stack separates test compilation).

                ## Source layout

                Document your directories and module boundaries here.

                """
                try starter.write(to: rulesFile, atomically: true, encoding: .utf8)
                print("create: \(rulesPath)")
            }
        } else {
            print("keep:   \(rulesPath) (already exists)")
            if hasCustomAgents {
                let bak = projectRoot.appendingPathComponent("AGENTS.md.pre-harness.bak")
                try? fm.removeItem(at: bak)
                try fm.copyItem(at: agentsFile, to: bak)
                print("backup: AGENTS.md -> AGENTS.md.pre-harness.bak (\(rulesPath) already exists)")
                backedUpInstructions.append("AGENTS.md.pre-harness.bak")
            }
            if hasCustomClaude {
                let bak = projectRoot.appendingPathComponent("CLAUDE.md.pre-harness.bak")
                try? fm.removeItem(at: bak)
                try fm.copyItem(at: claudeFile, to: bak)
                print("backup: CLAUDE.md -> CLAUDE.md.pre-harness.bak (\(rulesPath) already exists)")
                backedUpInstructions.append("CLAUDE.md.pre-harness.bak")
            }
            if hasCustomAgents || hasCustomClaude {
                try ensureRulesInManifest()
            }
        }

        // 4. build.sh, test.sh, ui-test.sh
        let stackBuild = harnessDir.appendingPathComponent("stacks/\(stack)/templates/build.sh")
        let projBuild = projectRoot.appendingPathComponent("scripts/build.sh")
        if stack != "none" && fm.fileExists(atPath: stackBuild.path) {
            try copyIfMissing(src: stackBuild, dstRel: "scripts/build.sh", executable: true)
        } else if !fm.fileExists(atPath: projBuild.path) {
            try """
            #!/bin/sh
            # Builds the project and runs linters/typechecks.
            # Replace this stub with your project's build + lint commands.
            set -eu
            echo "error: configure scripts/build.sh for this project" >&2
            exit 1

            """.write(to: projBuild, atomically: true, encoding: .utf8)
            try PlatformUtils.setExecutable(projBuild)
            print("create: scripts/build.sh (stub)")
        } else {
            print("keep:   scripts/build.sh (already exists)")
        }

        let stackTest = harnessDir.appendingPathComponent("stacks/\(stack)/templates/test.sh")
        let projTest = projectRoot.appendingPathComponent("scripts/test.sh")
        if stack != "none" && fm.fileExists(atPath: stackTest.path) {
            try copyIfMissing(src: stackTest, dstRel: "scripts/test.sh", executable: true)
        } else if !fm.fileExists(atPath: projTest.path) {
            try """
            #!/bin/sh
            # Runs unit tests. Supports optional --build-only flag for deferred-test tasks.
            # Replace this stub with your project's test command.
            set -eu
            echo "error: configure scripts/test.sh for this project" >&2
            exit 1

            """.write(to: projTest, atomically: true, encoding: .utf8)
            try PlatformUtils.setExecutable(projTest)
            print("create: scripts/test.sh (stub)")
        } else {
            print("keep:   scripts/test.sh (already exists)")
        }

        let stackUITest = harnessDir.appendingPathComponent("stacks/\(stack)/templates/ui-test.sh")
        if stack != "none" && fm.fileExists(atPath: stackUITest.path) {
            try copyIfMissing(src: stackUITest, dstRel: "scripts/ui-test.sh", executable: true)
        }

        // 5. .gitignore entries
        let gitignoreURL = projectRoot.appendingPathComponent(".gitignore")
        var giText = (try? String(contentsOf: gitignoreURL, encoding: .utf8)) ?? ""
        var giLines = giText.components(separatedBy: "\n")
        for entry in [".claude/settings.local.json", "planning/run/"] {
            if !giLines.contains(entry) {
                if !giText.isEmpty && !giText.hasSuffix("\n") { giText.append("\n") }
                giText.append("\(entry)\n")
                giLines.append(entry)
                print("ignore: \(entry)")
            }
        }
        try giText.write(to: gitignoreURL, atomically: true, encoding: .utf8)

        // 6. Back up pre-existing agent configs on first-time adoption
        var backedUpConfigs: [String] = []
        if firstAdoption {
            let effectiveProjectName: String = {
                if let existing = try? HarnessConfig.loadJSONObject(at: manifestURL),
                   let name = existing["projectName"] as? String, !name.isEmpty {
                    return name
                }
                return projectName
            }()
            let agyPluginRelDir = SyncEngine.antigravityPluginRelDir(for: effectiveProjectName)
            for cfgRel in HarnessConfig.dedupe([
                ".claude/settings.json",
                ".mcp.json",
                "opencode.json",
                "\(agyPluginRelDir)/plugin.json",
                "\(agyPluginRelDir)/mcp_config.json",
                "\(SyncEngine.legacyAntigravityPluginRelDir)/plugin.json",
                "\(SyncEngine.legacyAntigravityPluginRelDir)/mcp_config.json",
                SyncEngine.codexConfigRelPath,
                SyncEngine.geminiSettingsRelPath,
            ]) {
                let cfgURL = projectRoot.appendingPathComponent(cfgRel)
                if fm.fileExists(atPath: cfgURL.path) {
                    let bakRel = "\(cfgRel).pre-harness.bak"
                    let bakURL = projectRoot.appendingPathComponent(bakRel)
                    try? fm.removeItem(at: bakURL)
                    try fm.copyItem(at: cfgURL, to: bakURL)
                    print("backup: \(cfgRel) -> \(bakRel)")
                    backedUpConfigs.append(bakRel)
                }
            }
        }

        // 7. Vendor .harness/ if not already present
        if firstAdoption {
            let vendorFromUpstream = options.pin || options.ref.hasPrefix("v")
            let rc = try UpdateManager.update(
                options: .init(
                    project: projectRoot.path,
                    repo: options.repo,
                    ref: options.ref,
                    pin: options.pin,
                    fromDir: vendorFromUpstream ? nil : harnessDir.path,
                    noSync: true,
                    noDoctor: true
                ),
                projectRoot: projectRoot
            )
            if rc != 0 { return rc }
        }

        // 8. Sync from .harness/
        print("")
        let syncRC = try SyncEngine.sync(
            projectRoot: projectRoot,
            harnessDir: projectRoot.appendingPathComponent(".harness"),
            checkOnly: false
        )
        if syncRC != 0 { return syncRC }

        print("\nNext steps:")
        var step = 1
        print("  \(step). Edit harness.json (sourcePaths, testPaths, protectedPaths, deniedShellCommands, qa)."); step += 1
        print("  \(step). Wire scripts/build.sh and scripts/test.sh to your project."); step += 1
        if migratedInstructions {
            print("  \(step). Review the migrated project instructions in \(rulesPath) (trim or move deep reference docs to docs/ if scripts/check.sh warns on context size).")
        } else {
            print("  \(step). Add your project layout and conventions to \(rulesPath).")
        }
        step += 1
        if !backedUpInstructions.isEmpty {
            print("  \(step). Merge any project instructions from \(backedUpInstructions.joined(separator: " ")) into \(rulesPath), then remove the .pre-harness.bak file(s)."); step += 1
        }
        if !backedUpConfigs.isEmpty {
            print("  \(step). Merge any custom permissions or MCP servers from \(backedUpConfigs.joined(separator: " ")) into harness.json, re-run .harness/bin/harness sync, then remove the .pre-harness.bak file(s)."); step += 1
        }
        if stack != "none" && fm.fileExists(atPath: projectRoot.appendingPathComponent(".harness/stacks/\(stack)/SETUP.md").path) {
            print("  \(step). Follow .harness/stacks/\(stack)/SETUP.md to install recommended MCPs, plugins, and skills."); step += 1
        }
        print("  \(step). Run: scripts/update-harness.sh --status && .harness/bin/harness doctor && scripts/check.sh")
        return 0
    }
}
