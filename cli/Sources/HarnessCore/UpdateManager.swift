import Foundation

public enum UpdateManager {
    public static let vendoredMetaFile = ".vendored.json"
    private static let topLevelFiles = ["LICENSE", "README.md"]
    private static let alwaysDirs = ["bin", "core"]
    private static let ignoredNames: Set<String> = [
        ".git", ".DS_Store", "__pycache__", ".vendored.json", ".build", ".swiftpm",
    ]

    public struct UpdateOptions: Sendable {
        public var project: String?
        public var repo: String?
        public var ref: String?
        public var pin: Bool = false
        public var fromDir: String?
        public var local: Bool = false
        public var force: Bool = false
        public var stacks: String?
        public var noSync: Bool = false
        public var noDoctor: Bool = false

        public init(
            project: String? = nil,
            repo: String? = nil,
            ref: String? = nil,
            pin: Bool = false,
            fromDir: String? = nil,
            local: Bool = false,
            force: Bool = false,
            stacks: String? = nil,
            noSync: Bool = false,
            noDoctor: Bool = false
        ) {
            self.project = project
            self.repo = repo
            self.ref = ref
            self.pin = pin
            self.fromDir = fromDir
            self.local = local
            self.force = force
            self.stacks = stacks
            self.noSync = noSync
            self.noDoctor = noDoctor
        }
    }

    private static func shouldSkipPart(_ name: String) -> Bool {
        ignoredNames.contains(name) || name.hasSuffix(".pyc")
    }

    public static func collectDiskHashes(harnessDir: URL) -> [String: String] {
        let fm = FileManager.default
        var hashes: [String: String] = [:]
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: harnessDir.path, isDirectory: &isDir), isDir.boolValue else {
            return hashes
        }

        func walk(_ dir: URL) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else { return }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = item.lastPathComponent
                if shouldSkipPart(name) { continue }
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if vals?.isSymbolicLink == true { continue }
                if vals?.isDirectory == true {
                    walk(item)
                } else {
                    let rel = FileUtilities.relativePath(from: harnessDir, to: item)
                    if let h = try? SHA256.hex(fileAt: item) {
                        hashes[rel] = h
                    }
                }
            }
        }
        walk(harnessDir)
        return hashes
    }

    public static func diffVendored(harnessDir: URL, meta: [String: Any]) -> (modified: [String], added: [String], removed: [String]) {
        let expected = (meta["files"] as? [String: String]) ?? [:]
        let actual = collectDiskHashes(harnessDir: harnessDir)
        let modified = actual.compactMap { (p, h) in (expected[p] != nil && expected[p] != h) ? p : nil }.sorted()
        let added = actual.keys.filter { expected[$0] == nil }.sorted()
        let removed = expected.keys.filter { actual[$0] == nil }.sorted()
        return (modified, added, removed)
    }

    public static func readGitInfo(srcDir: URL) -> (commit: String, dirty: Bool, originURL: String) {
        guard let headRes = try? ProcessRunner.git(["rev-parse", "HEAD"], cwd: srcDir, check: false),
              headRes.succeeded else {
            return ("unknown", true, "")
        }
        let commit = headRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let stRes = try? ProcessRunner.git(["status", "--porcelain"], cwd: srcDir, check: false)
        let dirty = (stRes?.succeeded != true) || !(stRes?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let urlRes = try? ProcessRunner.git(["remote", "get-url", "origin"], cwd: srcDir, check: false)
        let origin = (urlRes?.succeeded == true) ? (urlRes?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : ""
        return (commit, dirty, origin)
    }

    private static func fetchRemoteRepo(repo: String, ref: String, dest: URL) throws -> String {
        let fm = FileManager.default
        let cloneRes = try ProcessRunner.git(
            ["clone", "--quiet", "--depth", "1", "--branch", ref, "--single-branch", repo, dest.path],
            check: false
        )
        if !cloneRes.succeeded {
            try? fm.removeItem(at: dest)
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)
            _ = try ProcessRunner.git(["init", "-q"], cwd: dest, check: true)
            _ = try ProcessRunner.git(["remote", "add", "origin", repo], cwd: dest, check: true)
            let fetchRes = try ProcessRunner.git(["fetch", "--quiet", "--depth", "1", "origin", ref], cwd: dest, check: false)
            if !fetchRes.succeeded {
                throw RunsError.message(
                    "Failed to fetch ref '\(ref)' from \(repo).\nclone error: \(cloneRes.stderr)\nfetch error: \(fetchRes.stderr)"
                )
            }
            _ = try ProcessRunner.git(["checkout", "-q", "FETCH_HEAD"], cwd: dest, check: true)
        }
        let head = try ProcessRunner.git(["rev-parse", "HEAD"], cwd: dest, check: true)
        return head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func iterSourceFiles(srcRoot: URL, stacks: [String]) throws -> [String] {
        let fm = FileManager.default
        var selected = Set<String>()

        for fname in topLevelFiles {
            let p = srcRoot.appendingPathComponent(fname)
            if fm.fileExists(atPath: p.path) {
                selected.insert(fname)
            }
        }

        func collectDir(_ base: URL) {
            func walk(_ dir: URL) {
                guard let items = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: []
                ) else { return }
                for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    let name = item.lastPathComponent
                    if shouldSkipPart(name) { continue }
                    let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if vals?.isSymbolicLink == true { continue }
                    if vals?.isDirectory == true {
                        walk(item)
                    } else {
                        selected.insert(FileUtilities.relativePath(from: srcRoot, to: item))
                    }
                }
            }
            walk(base)
        }

        for dname in alwaysDirs {
            let base = srcRoot.appendingPathComponent(dname)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: base.path, isDirectory: &isDir), isDir.boolValue else {
                throw HarnessConfigError.missingFile("Harness source is missing required directory: \(base.path)")
            }
            collectDir(base)
        }

        for stackName in stacks {
            let stackDir = srcRoot.appendingPathComponent("stacks/\(stackName)")
            guard fm.fileExists(atPath: stackDir.appendingPathComponent("stack.json").path) else {
                throw HarnessConfigError.missingFile("Stack '\(stackName)' not found in harness source at \(stackDir.path)")
            }
            collectDir(stackDir)
        }

        return selected.sorted()
    }

    public static func vendorTree(
        srcRoot: URL,
        projectRoot: URL,
        stacks: [String],
        repo: String,
        ref: String,
        commit: String,
        isLocal: Bool,
        dirtySource: Bool
    ) throws -> [String: Any] {
        let fm = FileManager.default
        let relFiles = try iterSourceFiles(srcRoot: srcRoot, stacks: stacks)
        let targetDir = projectRoot.appendingPathComponent(".harness")
        let pid = PlatformUtils.currentPID()
        let stageDir = projectRoot.appendingPathComponent(".harness.stage-\(pid)")
        let backupDir = projectRoot.appendingPathComponent(".harness.old-\(pid)")

        if fm.fileExists(atPath: stageDir.path) { try fm.removeItem(at: stageDir) }
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

        defer {
            if fm.fileExists(atPath: stageDir.path) { try? fm.removeItem(at: stageDir) }
        }

        var fileHashes: [String: String] = [:]
        for rel in relFiles {
            let srcFile = srcRoot.appendingPathComponent(rel)
            let dstFile = stageDir.appendingPathComponent(rel)
            try PlatformUtils.copyPreservingExecutable(from: srcFile, to: dstFile)
            fileHashes[rel] = try SHA256.hex(fileAt: dstFile)
        }

        var meta: [String: Any] = [
            "schemaVersion": 1,
            "repo": repo,
            "ref": ref,
            "commit": commit,
            "local": isLocal,
            "dirtySource": dirtySource,
            "stacks": stacks,
            "files": fileHashes,
        ]
        if isLocal {
            meta["localSource"] = srcRoot.standardizedFileURL.resolvingSymlinksInPath().path
        } else if ref.hasPrefix("v") {
            meta["cliVersion"] = ref
        }

        let metaJSON = try PlatformUtils.prettyJSON(meta, sortedKeys: false)
        try metaJSON.write(to: stageDir.appendingPathComponent(vendoredMetaFile), atomically: true, encoding: .utf8)

        if fm.fileExists(atPath: backupDir.path) || PlatformUtils.isSymlink(backupDir) {
            try fm.removeItem(at: backupDir)
        }
        let hadExisting = fm.fileExists(atPath: targetDir.path) || PlatformUtils.isSymlink(targetDir)
        if hadExisting {
            try fm.moveItem(at: targetDir, to: backupDir)
        }
        do {
            try fm.moveItem(at: stageDir, to: targetDir)
        } catch {
            if hadExisting && (fm.fileExists(atPath: backupDir.path) || PlatformUtils.isSymlink(backupDir)) && !fm.fileExists(atPath: targetDir.path) {
                try? fm.moveItem(at: backupDir, to: targetDir)
            }
            throw error
        }
        if fm.fileExists(atPath: backupDir.path) || PlatformUtils.isSymlink(backupDir) {
            try? fm.removeItem(at: backupDir)
        }
        return meta
    }

    public static func check(projectRoot: URL) -> Int32 {
        let fm = FileManager.default
        let harnessDir = projectRoot.appendingPathComponent(".harness")
        if !fm.fileExists(atPath: harnessDir.path) && !PlatformUtils.isSymlink(harnessDir) {
            PlatformUtils.writeStderr("warning: .harness directory is missing\n")
            return 1
        }
        if PlatformUtils.isSymlink(harnessDir) {
            print("ok: .harness is a symlink (skipping vendored integrity check)")
            return 0
        }
        if fm.fileExists(atPath: harnessDir.appendingPathComponent(".git").path) {
            print("warning: .harness is still a Git submodule (not vendored)")
            return 1
        }
        guard let meta = try? HarnessConfig.loadJSONObject(at: harnessDir.appendingPathComponent(vendoredMetaFile)) else {
            print("warning: .harness/.vendored.json is missing; run scripts/update-harness.sh to record provenance")
            return 1
        }

        let (modified, added, removed) = diffVendored(harnessDir: harnessDir, meta: meta)
        var warnings: [String] = []
        if !modified.isEmpty || !added.isEmpty || !removed.isEmpty {
            warnings.append(".harness has local edits not matching .vendored.json:")
            for p in modified { warnings.append("  modified: .harness/\(p)") }
            for p in added { warnings.append("  added:    .harness/\(p)") }
            for p in removed { warnings.append("  removed:  .harness/\(p)") }
            warnings.append("Export edits with scripts/update-harness.sh --export <harness-repo>, or refresh with --force.")
        }
        if (meta["local"] as? Bool) == true {
            let suffix = (meta["dirtySource"] as? Bool) == true ? " (from dirty working tree)" : ""
            let shortSha = String("\(meta["commit"] ?? "unknown")".prefix(12))
            warnings.append(
                ".harness was vendored from a local checkout\(suffix) at \(shortSha). "
                + "Push your harness changes and run scripts/update-harness.sh to lock to upstream."
            )
        }
        if !warnings.isEmpty {
            for line in warnings { print("warning: \(line)") }
            return 1
        }
        let shortSha = String("\(meta["commit"] ?? "unknown")".prefix(12))
        let ref = "\(meta["ref"] ?? "unknown")"
        print("ok: .harness matches .vendored.json (\(ref) @ \(shortSha))")
        return 0
    }

    public static func status(projectRoot: URL, offline: Bool) -> Int32 {
        let fm = FileManager.default
        let harnessDir = projectRoot.appendingPathComponent(".harness")
        guard let meta = try? HarnessConfig.loadJSONObject(at: harnessDir.appendingPathComponent(vendoredMetaFile)) else {
            if fm.fileExists(atPath: harnessDir.appendingPathComponent(".git").path) {
                print("Harness mode: Git submodule (not yet migrated to vendored)")
            } else if PlatformUtils.isSymlink(harnessDir) {
                print("Harness mode: symlink -> \(PlatformUtils.readSymlink(harnessDir) ?? "")")
            } else {
                print("Harness mode: unknown (.harness/.vendored.json not found)")
            }
            return 1
        }

        let repo = (meta["repo"] as? String) ?? HarnessConfig.defaultRepo
        let ref = (meta["ref"] as? String) ?? HarnessConfig.defaultRef
        let commit = (meta["commit"] as? String) ?? "unknown"
        let stacks = (meta["stacks"] as? [String]) ?? []
        var mode = (meta["local"] as? Bool) == true ? "vendored (local checkout)" : "vendored"
        if (meta["dirtySource"] as? Bool) == true { mode += " [dirty source]" }

        print("Harness mode:   \(mode)")
        print("Repository:     \(repo)")
        print("Ref:            \(ref)")
        print("Commit:         \(commit)")
        print("Active stacks:  \(stacks.isEmpty ? "none" : stacks.joined(separator: ", "))")

        let (modified, added, removed) = diffVendored(harnessDir: harnessDir, meta: meta)
        if !modified.isEmpty || !added.isEmpty || !removed.isEmpty {
            print("Local changes:")
            for p in modified { print("  modified: .harness/\(p)") }
            for p in added { print("  added:    .harness/\(p)") }
            for p in removed { print("  removed:  .harness/\(p)") }
        } else {
            print("Local changes:  none")
        }

        if let localEnv = ProcessInfo.processInfo.environment["HARNESS_LOCAL_REPO"], !localEnv.isEmpty {
            let localURL = URL(fileURLWithPath: localEnv)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: localURL.path, isDirectory: &isDir), isDir.boolValue {
                let (lCommit, lDirty, _) = readGitInfo(srcDir: localURL)
                let dirtyTag = lDirty ? " (dirty)" : ""
                let state = (lCommit == commit && !lDirty) ? "up to date" : "local HEAD is \(lCommit.prefix(12))\(dirtyTag)"
                print("Local repo:     \(localEnv) — \(state)")
            }
        }

        if !offline && !repo.isEmpty {
            if let res = try? ProcessRunner.git(["ls-remote", repo, ref], check: false),
               res.succeeded,
               let firstLine = res.stdout.components(separatedBy: "\n").first,
               let remoteSha = firstLine.split(whereSeparator: \.isWhitespace).first.map(String.init),
               !remoteSha.isEmpty {
                if remoteSha == commit {
                    print("Upstream:       up to date (\(remoteSha.prefix(12)))")
                } else {
                    print("Upstream:       update available (\(commit.prefix(12)) -> \(remoteSha.prefix(12)))")
                }
            } else {
                print("Upstream:       unreachable (or ref is a commit SHA)")
            }
        }
        return 0
    }

    public static func exportEdits(projectRoot: URL, destArg: String?) throws -> Int32 {
        let destStr = (destArg?.isEmpty == false ? destArg : ProcessInfo.processInfo.environment["HARNESS_LOCAL_REPO"]) ?? ""
        guard !destStr.isEmpty else {
            PlatformUtils.writeStderr("error: specify a target harness checkout path (--export <dir>) or set HARNESS_LOCAL_REPO.\n")
            return 2
        }
        let destRoot = URL(fileURLWithPath: destStr).standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        let looksValid = (fm.fileExists(atPath: destRoot.appendingPathComponent("cli/Package.swift").path)
            || fm.fileExists(atPath: destRoot.appendingPathComponent("bin/harness").path))
            && fm.fileExists(atPath: destRoot.appendingPathComponent("core").path)
        guard looksValid else {
            PlatformUtils.writeStderr("error: \(destRoot.path) does not look like an agent-harness checkout\n")
            return 1
        }
        let harnessDir = projectRoot.appendingPathComponent(".harness")
        guard fm.fileExists(atPath: harnessDir.path) else {
            PlatformUtils.writeStderr("error: missing \(harnessDir.path)\n")
            return 1
        }

        let toCopy: [String]
        let removed: [String]
        if let meta = try? HarnessConfig.loadJSONObject(at: harnessDir.appendingPathComponent(vendoredMetaFile)) {
            let (mod, add, rem) = diffVendored(harnessDir: harnessDir, meta: meta)
            toCopy = mod + add
            removed = rem
            if toCopy.isEmpty && removed.isEmpty {
                print("No local edits in .harness/ to export.")
                return 0
            }
        } else {
            toCopy = collectDiskHashes(harnessDir: harnessDir).keys.sorted()
            removed = []
        }

        for rel in toCopy {
            let src = harnessDir.appendingPathComponent(rel)
            let dst = destRoot.appendingPathComponent(rel)
            try PlatformUtils.copyPreservingExecutable(from: src, to: dst)
            print("exported: \(rel) -> \(dst.path)")
        }
        for rel in removed {
            print("note: .harness/\(rel) was removed locally; delete \(destRoot.appendingPathComponent(rel).path) manually if intended")
        }

        print("\nNext steps in your harness repo:")
        print("  cd \(destRoot.path)")
        print("  git diff")
        print("  swift test --package-path cli")
        print("  # commit & push, then run scripts/update-harness.sh in this project")
        return 0
    }

    public static func update(options: UpdateOptions, projectRoot: URL) throws -> Int32 {
        let fm = FileManager.default
        let harnessDir = projectRoot.appendingPathComponent(".harness")

        if fm.fileExists(atPath: harnessDir.path) && !PlatformUtils.isSymlink(harnessDir) && fm.fileExists(atPath: harnessDir.appendingPathComponent(".git").path) {
            PlatformUtils.writeStderr(
                "error: .harness is currently a Git submodule. Remove the submodule first:\n"
                + "  git submodule deinit -f .harness && git rm -f .harness && rm -rf .git/modules/.harness\n"
            )
            return 1
        }

        if fm.fileExists(atPath: harnessDir.path) && !PlatformUtils.isSymlink(harnessDir) && !options.force,
           let existingMeta = try? HarnessConfig.loadJSONObject(at: harnessDir.appendingPathComponent(vendoredMetaFile)) {
            let (mod, add, rem) = diffVendored(harnessDir: harnessDir, meta: existingMeta)
            if !mod.isEmpty || !add.isEmpty || !rem.isEmpty {
                PlatformUtils.writeStderr("error: .harness has unexported local edits:\n")
                for p in mod { PlatformUtils.writeStderr("  modified: .harness/\(p)\n") }
                for p in add { PlatformUtils.writeStderr("  added:    .harness/\(p)\n") }
                for p in rem { PlatformUtils.writeStderr("  removed:  .harness/\(p)\n") }
                PlatformUtils.writeStderr("Export them first (scripts/update-harness.sh --export <harness-repo>) or re-run with --force to discard them.\n")
                return 1
            }
        }

        var manifest = try HarnessConfig.loadJSONObject(at: projectRoot.appendingPathComponent("harness.json"))
        let harnessCfg = (manifest["harness"] as? [String: Any]) ?? [:]
        let repo = options.repo ?? ((harnessCfg["repo"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? HarnessConfig.defaultRepo)
        let ref = options.ref ?? ((harnessCfg["ref"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? HarnessConfig.defaultRef)

        let stacks: [String]
        if let rawStacks = options.stacks {
            stacks = rawStacks.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } else {
            stacks = (manifest["stacks"] as? [String]) ?? []
        }

        let localSrc: URL?
        if let fromDir = options.fromDir, !fromDir.isEmpty {
            localSrc = URL(fileURLWithPath: fromDir).standardizedFileURL.resolvingSymlinksInPath()
        } else if options.local {
            guard let envLocal = ProcessInfo.processInfo.environment["HARNESS_LOCAL_REPO"], !envLocal.isEmpty else {
                PlatformUtils.writeStderr("error: --local requires HARNESS_LOCAL_REPO to be set\n")
                return 2
            }
            localSrc = URL(fileURLWithPath: envLocal).standardizedFileURL.resolvingSymlinksInPath()
        } else {
            localSrc = nil
        }

        let meta: [String: Any]
        let sourceDesc: String

        if let localSrc {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: localSrc.path, isDirectory: &isDir), isDir.boolValue else {
                PlatformUtils.writeStderr("error: local harness directory not found: \(localSrc.path)\n")
                return 1
            }
            let (commit, dirty, originURL) = readGitInfo(srcDir: localSrc)
            let effectiveRepo = options.repo
                ?? ((harnessCfg["repo"] as? String).flatMap { $0.isEmpty ? nil : $0 })
                ?? (originURL.isEmpty ? nil : originURL)
                ?? HarnessConfig.defaultRepo
            meta = try vendorTree(
                srcRoot: localSrc,
                projectRoot: projectRoot,
                stacks: stacks,
                repo: effectiveRepo,
                ref: ref,
                commit: commit,
                isLocal: true,
                dirtySource: dirty
            )
            sourceDesc = "local \(localSrc.path) @ \(commit.prefix(12))" + (dirty ? " (dirty)" : "")
        } else {
            let tmp = fm.temporaryDirectory.appendingPathComponent("agent-harness-fetch-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            let cloneDir = tmp.appendingPathComponent("src")
            let commit = try fetchRemoteRepo(repo: repo, ref: ref, dest: cloneDir)
            meta = try vendorTree(
                srcRoot: cloneDir,
                projectRoot: projectRoot,
                stacks: stacks,
                repo: repo,
                ref: ref,
                commit: commit,
                isLocal: false,
                dirtySource: false
            )
            sourceDesc = "\(repo) (\(ref) @ \(commit.prefix(12)))"
        }

        if options.pin {
            var updatedCfg = harnessCfg
            updatedCfg["repo"] = meta["repo"]
            updatedCfg["ref"] = ref
            manifest["harness"] = updatedCfg
            let json = try PlatformUtils.prettyJSON(manifest, sortedKeys: false)
            try json.write(to: projectRoot.appendingPathComponent("harness.json"), atomically: true, encoding: .utf8)
            print("pinned: harness.json -> \(meta["repo"] ?? repo) @ \(ref)")
        }

        let fileCount = (meta["files"] as? [String: String])?.count ?? 0
        let stackStr = stacks.isEmpty ? "none" : stacks.joined(separator: ", ")
        print("vendored: .harness (\(fileCount) files, stacks: \(stackStr)) from \(sourceDesc)")

        var childEnv = ProcessInfo.processInfo.environment
        childEnv["HARNESS_PROJECT_ROOT"] = projectRoot.path
        childEnv.removeValue(forKey: "HARNESS_DIR")

        // Pre-warm companion stack binaries when updating to a tagged v* release (non-fatal if offline).
        if localSrc == nil && ref.hasPrefix("v") {
            if let cfg = try? HarnessConfig.loadMerged(projectRoot: projectRoot, harnessDir: harnessDir) {
                let execShim = harnessDir.appendingPathComponent("bin/harness-exec")
                if fm.fileExists(atPath: execShim.path) && PlatformUtils.isExecutable(execShim) {
                    for tool in cfg.stackCLIs {
                        _ = try? ProcessRunner.run(
                            executable: execShim.path,
                            arguments: [tool, "--version"],
                            cwd: projectRoot,
                            environment: childEnv,
                            check: false
                        )
                    }
                }
            }
        }

        guard !options.noSync || !options.noDoctor else {
            return 0
        }

        // Delegate `sync` and `doctor` to the newly-vendored harness binary so upgrades always execute
        // the NEW version's sync/doctor logic rather than the old in-process binary.
        let launchSpec: (executable: String, prefixArgs: [String])? = {
            #if os(Windows)
            let psScript = harnessDir.appendingPathComponent("bin/harness.ps1")
            guard fm.fileExists(atPath: psScript.path),
                  let ps = ProcessRunner.findExecutable("pwsh", environment: childEnv)?.path
                      ?? ProcessRunner.findExecutable("powershell", environment: childEnv)?.path else {
                return nil
            }
            return (ps, ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", psScript.path])
            #else
            let shLauncher = harnessDir.appendingPathComponent("bin/harness")
            guard fm.fileExists(atPath: shLauncher.path), PlatformUtils.isExecutable(shLauncher) else {
                return nil
            }
            return (shLauncher.path, [])
            #endif
        }()

        var canDelegateToNewBinary = false
        if let spec = launchSpec {
            let probe = try? ProcessRunner.run(
                executable: spec.executable,
                arguments: spec.prefixArgs + ["--version"],
                cwd: projectRoot,
                environment: childEnv,
                check: false
            )
            if probe?.succeeded == true {
                canDelegateToNewBinary = true
            }
        }

        if !options.noSync {
            if canDelegateToNewBinary, let spec = launchSpec {
                let rc = try ProcessRunner.runPassthrough(
                    executable: spec.executable,
                    arguments: spec.prefixArgs + ["sync"],
                    cwd: projectRoot,
                    environment: childEnv
                )
                if rc != 0 { return rc }
            } else {
                let rc = try SyncEngine.sync(projectRoot: projectRoot, harnessDir: harnessDir, checkOnly: false)
                if rc != 0 { return rc }
            }
        }
        if !options.noDoctor {
            if canDelegateToNewBinary, let spec = launchSpec {
                _ = try ProcessRunner.runPassthrough(
                    executable: spec.executable,
                    arguments: spec.prefixArgs + ["doctor"],
                    cwd: projectRoot,
                    environment: childEnv
                )
            } else {
                _ = try Doctor.run(projectRoot: projectRoot, harnessDir: harnessDir)
            }
        }
        return 0
    }
}
