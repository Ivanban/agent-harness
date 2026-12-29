import Foundation

public enum RunsError: Error, CustomStringConvertible {
    case message(String)
    public var description: String {
        switch self {
        case .message(let m): return m
        }
    }
}

/// Manages parallel plan runs using a reusable Git worktree slot pool and atomic stage locks.
public enum RunsManager {
    public static let defaultMaxSlots = 3
    private static let slugRegex = try! NSRegularExpression(pattern: #"^[a-z0-9][a-z0-9-]{0,31}$"#)

    public static func validateSlug(_ slug: String) throws {
        let range = NSRange(slug.startIndex..., in: slug)
        guard slugRegex.firstMatch(in: slug, range: range) != nil else {
            throw RunsError.message(
                "Invalid run slug '\(slug)'. Use 1–32 lowercase letters, digits, or hyphens (starting with a letter or digit)."
            )
        }
    }

    public static func nowISO() -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        return fmt.string(from: Date())
    }

    public static func humanAge(_ ts: String) -> String {
        guard !ts.isEmpty else { return "-" }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        guard let dt = fmt.date(from: ts) else { return "-" }
        let delta = max(0, Int(Date().timeIntervalSince(dt)))
        if delta < 60 { return "\(delta)s ago" }
        if delta < 3600 { return "\(delta / 60)m ago" }
        if delta < 86400 { return "\(delta / 3600)h ago" }
        return "\(delta / 86400)d ago"
    }

    public static func getRepoTopology(startDir: URL? = nil) throws -> (mainRoot: URL, commonDir: URL) {
        let cwd = (startDir ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            .standardizedFileURL.resolvingSymlinksInPath()
        let commonRaw = try ProcessRunner.git(["rev-parse", "--git-common-dir"], cwd: cwd, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let commonDir: URL
        if commonRaw.hasPrefix("/") || (commonRaw.count >= 2 && commonRaw[commonRaw.index(after: commonRaw.startIndex)] == ":") {
            commonDir = URL(fileURLWithPath: commonRaw).standardizedFileURL.resolvingSymlinksInPath()
        } else {
            commonDir = cwd.appendingPathComponent(commonRaw).standardizedFileURL.resolvingSymlinksInPath()
        }

        let wtOut = try ProcessRunner.git(["worktree", "list", "--porcelain"], cwd: cwd, check: true).stdout
        var mainRoot: URL?
        for line in wtOut.components(separatedBy: "\n") {
            if line.hasPrefix("worktree ") {
                let p = String(line.dropFirst("worktree ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                mainRoot = URL(fileURLWithPath: p).standardizedFileURL.resolvingSymlinksInPath()
                break
            }
        }
        if mainRoot == nil {
            let top = try ProcessRunner.git(["rev-parse", "--show-toplevel"], cwd: cwd, check: true)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            mainRoot = URL(fileURLWithPath: top).standardizedFileURL.resolvingSymlinksInPath()
        }
        return (mainRoot!, commonDir)
    }

    public static func listRegisteredWorktrees(repoDir: URL) throws -> Set<String> {
        let out = try ProcessRunner.git(["worktree", "list", "--porcelain"], cwd: repoDir, check: true).stdout
        var paths = Set<String>()
        for line in out.components(separatedBy: "\n") where line.hasPrefix("worktree ") {
            let p = String(line.dropFirst("worktree ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            paths.insert(URL(fileURLWithPath: p).standardizedFileURL.resolvingSymlinksInPath().path)
        }
        return paths
    }

    public static func defaultBaseBranch(mainRoot: URL) -> String {
        if let cur = try? ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: mainRoot, check: false)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines),
           !cur.isEmpty, cur != "HEAD", !cur.hasPrefix("auto/") {
            return cur
        }
        for candidate in ["main", "master"] {
            if let res = try? ProcessRunner.git(["show-ref", "--verify", "--quiet", "refs/heads/\(candidate)"], cwd: mainRoot, check: false),
               res.succeeded {
                return candidate
            }
        }
        return "HEAD"
    }

    public static func branchExists(repoDir: URL, branch: String) -> Bool {
        (try? ProcessRunner.git(["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], cwd: repoDir, check: false).succeeded) ?? false
    }

    public static func isTreeDirty(repoDir: URL) -> Bool {
        guard let res = try? ProcessRunner.git(["status", "--porcelain", "-uall"], cwd: repoDir, check: false) else {
            return false
        }
        for raw in res.stdout.components(separatedBy: "\n") {
            guard raw.count >= 4 else { continue }
            var p = String(raw.dropFirst(3))
            if let arrow = p.range(of: " -> ") { p = String(p[arrow.upperBound...]) }
            if p.hasPrefix("\"") && p.hasSuffix("\"") && p.count >= 2 { p = String(p.dropFirst().dropLast()) }
            if p == "planning/run" || p.hasPrefix("planning/run/") { continue }
            return true
        }
        return false
    }

    private static func stateDir(_ commonDir: URL) throws -> URL {
        let d = commonDir.appendingPathComponent("harness-runs")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func locksDir(_ commonDir: URL) throws -> URL {
        let d = commonDir.appendingPathComponent("harness-locks")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func slotsPath(_ commonDir: URL) throws -> URL {
        try stateDir(commonDir).appendingPathComponent("slots.json")
    }

    private static func runMetaPath(_ commonDir: URL, slug: String) throws -> URL {
        try stateDir(commonDir).appendingPathComponent("runs/\(slug).json")
    }

    private static func loadJSONOrDefault(_ url: URL, defaultVal: [String: Any]) -> [String: Any] {
        (try? HarnessConfig.loadJSONObject(at: url)) ?? defaultVal
    }

    private static func atomicWriteJSON(_ dict: [String: Any], to url: URL) throws {
        let str = try PlatformUtils.prettyJSON(dict, sortedKeys: true)
        try PlatformUtils.atomicWrite(str, to: url)
    }

    public static func acquireLock(
        commonDir: URL,
        stage: String,
        ownerPID: Int32,
        runID: String = "",
        timeout: Double = 0.0
    ) throws -> Bool {
        let lockPath = try locksDir(commonDir).appendingPathComponent("\(stage).lock")
        let ownerFile = lockPath.appendingPathComponent("owner.json")
        let fm = FileManager.default
        let start = Date()
        var announcedWait = false

        while true {
            do {
                try fm.createDirectory(at: lockPath, withIntermediateDirectories: false)
                try atomicWriteJSON([
                    "pid": Int(ownerPID),
                    "run": runID,
                    "stage": stage,
                    "started": nowISO(),
                ], to: ownerFile)
                return true
            } catch {
                let info = loadJSONOrDefault(ownerFile, defaultVal: [:])
                var holderPID = info["pid"] as? Int
                let holderRun = (info["run"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"

                if info.isEmpty {
                    if let attrs = try? fm.attributesOfItem(atPath: lockPath.path),
                       let mdate = attrs[.modificationDate] as? Date {
                        if Date().timeIntervalSince(mdate) < 1.0 {
                            Thread.sleep(forTimeInterval: 0.1)
                            continue
                        }
                    } else {
                        continue
                    }
                    holderPID = nil
                }

                if let hpid = holderPID, Int32(hpid) == ownerPID {
                    return true
                }
                if let hpid = holderPID, PlatformUtils.pidAlive(Int32(hpid)) {
                    if timeout > 0 && Date().timeIntervalSince(start) >= timeout {
                        return false
                    }
                    if !announcedWait {
                        PlatformUtils.writeStderr("Waiting for '\(stage)' lock (held by run '\(holderRun)', pid \(hpid))...\n")
                        announcedWait = true
                    }
                    Thread.sleep(forTimeInterval: 0.5)
                } else {
                    try? fm.removeItem(at: lockPath)
                }
            }
        }
    }

    public static func releaseLock(commonDir: URL, stage: String, ownerPID: Int32? = nil) throws {
        let lockPath = try locksDir(commonDir).appendingPathComponent("\(stage).lock")
        let fm = FileManager.default
        guard fm.fileExists(atPath: lockPath.path) else { return }
        if let ownerPID {
            let info = loadJSONOrDefault(lockPath.appendingPathComponent("owner.json"), defaultVal: [:])
            if let hpid = info["pid"] as? Int, Int32(hpid) != ownerPID, PlatformUtils.pidAlive(Int32(hpid)) {
                return
            }
        }
        try? fm.removeItem(at: lockPath)
    }

    private static func reconcileSlots(mainRoot: URL, commonDir: URL, slotsDoc: [String: Any]) throws -> [String: Any] {
        let registered = try listRegisteredWorktrees(repoDir: mainRoot)
        var doc = slotsDoc
        var slots = (doc["slots"] as? [String: [String: Any]]) ?? [:]
        var changed = false
        let fm = FileManager.default

        for (slotKey, entry) in slots {
            guard let wtStr = entry["path"] as? String else { continue }
            let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: wt.path, isDirectory: &isDir) && isDir.boolValue
            if !exists || !registered.contains(wt.path) {
                if let runSlug = entry["run"] as? String, !runSlug.isEmpty {
                    try? fm.removeItem(at: try runMetaPath(commonDir, slug: runSlug))
                    DesignerBridge.removeActiveMirror(mainRoot: mainRoot, slug: runSlug)
                }
                slots.removeValue(forKey: slotKey)
                changed = true
            }
        }
        doc["slots"] = slots
        if changed {
            try atomicWriteJSON(doc, to: try slotsPath(commonDir))
        }
        return doc
    }

    private static func countActiveSlots(_ slotsDoc: [String: Any]) -> Int {
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        return slots.values.filter { ($0["run"] as? String).map { !$0.isEmpty } ?? false }.count
    }

    private static func emitShellEnv(
        slug: String,
        slot: Int,
        activeSlots: Int,
        worktree: URL,
        branch: String,
        mainRoot: URL,
        commonDir: URL
    ) {
        let pairs: [(String, String)] = [
            ("HARNESS_RUN_ID", slug),
            ("HARNESS_SLOT", String(slot)),
            ("HARNESS_SLOTS", String(max(1, activeSlots))),
            ("HARNESS_WORKTREE", worktree.path),
            ("HARNESS_BRANCH", branch),
            ("HARNESS_MAIN_ROOT", mainRoot.path),
            ("HARNESS_COMMON_DIR", commonDir.path),
        ]
        for (k, v) in pairs {
            print("export \(k)=\(ShellQuote.quote(v))")
        }
    }

    private static func resolveWorktreeBase(mainRoot: URL, override: String?) -> URL {
        let raw = (override?.isEmpty == false ? override! : (ProcessInfo.processInfo.environment["HARNESS_WORKTREE_DIR"] ?? ""))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") {
                return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath()
            }
            return mainRoot.appendingPathComponent(expanded).standardizedFileURL.resolvingSymlinksInPath()
        }
        return mainRoot.deletingLastPathComponent()
            .appendingPathComponent("\(mainRoot.lastPathComponent)-wt")
            .standardizedFileURL.resolvingSymlinksInPath()
    }

    private static func copyLocalSettings(mainRoot: URL, worktree: URL) {
        let fm = FileManager.default
        let src = mainRoot.appendingPathComponent(".claude/settings.local.json")
        let dst = worktree.appendingPathComponent(".claude/settings.local.json")
        if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) {
            try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: src, to: dst)
        }
    }

    public static func ensureRun(
        slug: String,
        base: String? = nil,
        maxSlots: Int? = nil,
        worktreeDir: String? = nil,
        quiet: Bool = false
    ) throws -> Int32 {
        try validateSlug(slug)
        let branch = "auto/\(slug)"
        let (mainRoot, commonDir) = try getRepoTopology()
        let envMax = ProcessInfo.processInfo.environment["HARNESS_MAX_SLOTS"].flatMap(Int.init)
        let effectiveMax = max(1, (maxSlots ?? 0) > 0 ? maxSlots! : (envMax ?? defaultMaxSlots))
        let wtBase = resolveWorktreeBase(mainRoot: mainRoot, override: worktreeDir)
        let myPID = PlatformUtils.currentPID()

        guard try acquireLock(commonDir: commonDir, stage: "meta", ownerPID: myPID, runID: slug, timeout: 30.0) else {
            PlatformUtils.writeStderr("error: timed out waiting for slot metadata lock\n")
            return 1
        }
        defer { try? releaseLock(commonDir: commonDir, stage: "meta", ownerPID: myPID) }

        var slotsDoc = try reconcileSlots(
            mainRoot: mainRoot,
            commonDir: commonDir,
            slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()])
        )
        var slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        let registered = try listRegisteredWorktrees(repoDir: mainRoot)

        // 1. Reuse existing assignment for this slug
        for slotKey in slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
            if var entry = slots[slotKey], (entry["run"] as? String) == slug, let wtStr = entry["path"] as? String {
                let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
                let curBranch = (try? ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: wt, check: false))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if curBranch != branch {
                    if isTreeDirty(repoDir: wt) {
                        PlatformUtils.writeStderr("error: slot \(slotKey) (\(wt.path)) has uncommitted changes on \(curBranch)\n")
                        return 1
                    }
                    _ = try ProcessRunner.git(["checkout", "-q", branch], cwd: wt, check: true)
                }
                entry["updated"] = nowISO()
                slots[slotKey] = entry
                slotsDoc["slots"] = slots
                try atomicWriteJSON(slotsDoc, to: try slotsPath(commonDir))
                if !quiet {
                    emitShellEnv(slug: slug, slot: Int(slotKey) ?? 1, activeSlots: countActiveSlots(slotsDoc), worktree: wt, branch: branch, mainRoot: mainRoot, commonDir: commonDir)
                }
                return 0
            }
        }

        // 2. Lowest available slot 1..effectiveMax
        var chosenSlot: Int?
        for idx in 1...effectiveMax {
            let entry = slots[String(idx)]
            let activeRun = entry?["run"] as? String
            if entry == nil || activeRun == nil || activeRun!.isEmpty {
                chosenSlot = idx
                break
            }
        }
        guard let slotIdx = chosenSlot else {
            let active = slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }).compactMap { k -> String? in
                guard let run = slots[k]?["run"] as? String, !run.isEmpty else { return nil }
                return "\(run) (slot \(k))"
            }.joined(separator: ", ")
            PlatformUtils.writeStderr(
                "error: all \(effectiveMax) worktree slot(s) are in use (\(active)). "
                + "Finish and merge one (`scripts/run-plan.sh merge <slug>`), clean one (`scripts/run-plan.sh clean <slug>`), "
                + "or raise HARNESS_MAX_SLOTS.\n"
            )
            return 1
        }

        let slotKey = String(slotIdx)
        let wt: URL
        if let existingPath = slots[slotKey]?["path"] as? String, !existingPath.isEmpty {
            wt = URL(fileURLWithPath: existingPath).standardizedFileURL.resolvingSymlinksInPath()
        } else {
            wt = wtBase.appendingPathComponent("slot-\(slotIdx)").standardizedFileURL.resolvingSymlinksInPath()
        }
        let baseRef = (base?.isEmpty == false ? base! : defaultBaseBranch(mainRoot: mainRoot))
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let wtExists = fm.fileExists(atPath: wt.path, isDirectory: &isDir)

        if wtExists && isDir.boolValue && registered.contains(wt.path) {
            if isTreeDirty(repoDir: wt) {
                PlatformUtils.writeStderr("error: free slot \(slotIdx) (\(wt.path)) has uncommitted changes. Inspect or run git status there.\n")
                return 1
            }
            if branchExists(repoDir: mainRoot, branch: branch) {
                _ = try ProcessRunner.git(["checkout", "-q", branch], cwd: wt, check: true)
            } else {
                _ = try ProcessRunner.git(["checkout", "-q", "-b", branch, baseRef], cwd: wt, check: true)
            }
        } else {
            if wtExists {
                PlatformUtils.writeStderr("error: directory \(wt.path) already exists but is not a registered git worktree.\n")
                return 1
            }
            try fm.createDirectory(at: wtBase, withIntermediateDirectories: true)
            if branchExists(repoDir: mainRoot, branch: branch) {
                _ = try ProcessRunner.git(["worktree", "add", "-q", wt.path, branch], cwd: mainRoot, check: true)
            } else {
                _ = try ProcessRunner.git(["worktree", "add", "-q", "-b", branch, wt.path, baseRef], cwd: mainRoot, check: true)
            }
        }

        copyLocalSettings(mainRoot: mainRoot, worktree: wt)

        let runDir = wt.appendingPathComponent("planning/run")
        try fm.createDirectory(at: runDir.appendingPathComponent("logs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: runDir.appendingPathComponent("arbiter"), withIntermediateDirectories: true)
        let baseFile = runDir.appendingPathComponent("base-\(branch.replacingOccurrences(of: "/", with: "-"))")
        if !fm.fileExists(atPath: baseFile.path) {
            let sha = try ProcessRunner.git(["rev-parse", "HEAD"], cwd: wt, check: true).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            try (sha + "\n").write(to: baseFile, atomically: true, encoding: .utf8)
        }
        let revRound = runDir.appendingPathComponent("review-round")
        if !fm.fileExists(atPath: revRound.path) { try "0\n".write(to: revRound, atomically: true, encoding: .utf8) }
        let qaRound = runDir.appendingPathComponent("qa-round")
        if !fm.fileExists(atPath: qaRound.path) { try "0\n".write(to: qaRound, atomically: true, encoding: .utf8) }

        slots[slotKey] = [
            "path": wt.path,
            "run": slug,
            "branch": branch,
            "updated": nowISO(),
        ]
        slotsDoc["slots"] = slots
        try atomicWriteJSON(slotsDoc, to: try slotsPath(commonDir))

        let metaURL = try runMetaPath(commonDir, slug: slug)
        var meta = loadJSONOrDefault(metaURL, defaultVal: [:])
        meta["slug"] = slug
        meta["slot"] = slotIdx
        meta["worktree"] = wt.path
        meta["branch"] = branch
        meta["stage"] = (meta["stage"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "idle"
        meta["task"] = (meta["task"] as? String) ?? ""
        meta["attempt"] = (meta["attempt"] as? Int) ?? 0
        meta["updated"] = nowISO()
        try atomicWriteJSON(meta, to: metaURL)
        DesignerBridge.refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: slug)

        if !quiet {
            emitShellEnv(slug: slug, slot: slotIdx, activeSlots: countActiveSlots(slotsDoc), worktree: wt, branch: branch, mainRoot: mainRoot, commonDir: commonDir)
        }
        return 0
    }

    public static func lookupRun(slug: String) throws -> Int32 {
        try validateSlug(slug)
        let (mainRoot, commonDir) = try getRepoTopology()
        let slotsDoc = try reconcileSlots(mainRoot: mainRoot, commonDir: commonDir, slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()]))
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        for slotKey in slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
            if let entry = slots[slotKey], (entry["run"] as? String) == slug, let wtStr = entry["path"] as? String {
                let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
                emitShellEnv(
                    slug: slug,
                    slot: Int(slotKey) ?? 1,
                    activeSlots: countActiveSlots(slotsDoc),
                    worktree: wt,
                    branch: (entry["branch"] as? String) ?? "auto/\(slug)",
                    mainRoot: mainRoot,
                    commonDir: commonDir
                )
                return 0
            }
        }
        PlatformUtils.writeStderr("error: no active run named '\(slug)'. Run `scripts/run-plan.sh status` to see active runs.\n")
        return 1
    }

    public static func detectCurrent(cwd: String? = nil) throws -> Int32 {
        let dir = (cwd?.isEmpty == false ? URL(fileURLWithPath: cwd!) : URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
            .standardizedFileURL.resolvingSymlinksInPath()
        guard let (mainRoot, commonDir) = try? getRepoTopology(startDir: dir) else { return 1 }
        let slotsDoc = try reconcileSlots(mainRoot: mainRoot, commonDir: commonDir, slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()]))
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        for slotKey in slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
            guard let entry = slots[slotKey],
                  let slug = entry["run"] as? String, !slug.isEmpty,
                  let wtStr = entry["path"] as? String else { continue }
            let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
            if dir.path == wt.path || dir.path.hasPrefix(wt.path + "/") {
                emitShellEnv(
                    slug: slug,
                    slot: Int(slotKey) ?? 1,
                    activeSlots: countActiveSlots(slotsDoc),
                    worktree: wt,
                    branch: (entry["branch"] as? String) ?? "auto/\(slug)",
                    mainRoot: mainRoot,
                    commonDir: commonDir
                )
                return 0
            }
        }
        return 1
    }

    public static func updateState(slug: String, stage: String?, task: String?, attempt: Int?, pid: Int?) throws -> Int32 {
        try validateSlug(slug)
        let (_, commonDir) = try getRepoTopology()
        let path = try runMetaPath(commonDir, slug: slug)
        var meta = loadJSONOrDefault(path, defaultVal: ["slug": slug])
        if let stage { meta["stage"] = stage }
        if let task { meta["task"] = task }
        if let attempt { meta["attempt"] = attempt }
        if let pid { meta["pid"] = pid }
        meta["updated"] = nowISO()
        try atomicWriteJSON(meta, to: path)
        return 0
    }

    public static func listRuns() throws -> Int32 {
        let (mainRoot, commonDir) = try getRepoTopology()
        let slotsDoc = try reconcileSlots(mainRoot: mainRoot, commonDir: commonDir, slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()]))
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        for slotKey in slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
            guard let entry = slots[slotKey], let slug = entry["run"] as? String, !slug.isEmpty else { continue }
            let meta = loadJSONOrDefault(try runMetaPath(commonDir, slug: slug), defaultVal: [:])
            let fields = [
                slug,
                slotKey,
                (entry["branch"] as? String) ?? "auto/\(slug)",
                (entry["path"] as? String) ?? "",
                (meta["stage"] as? String) ?? "idle",
            ]
            print(fields.joined(separator: "\t"))
        }
        return 0
    }

    private static func readStatusTSV(wt: URL) -> (blocked: Int, failed: Int) {
        let p = wt.appendingPathComponent("planning/run/status.tsv")
        guard let text = try? String(contentsOf: p, encoding: .utf8) else { return (0, 0) }
        var latest: [String: String] = [:]
        for line in text.components(separatedBy: "\n") {
            let parts = line.components(separatedBy: "\t")
            if parts.count >= 2 && !parts[0].isEmpty {
                latest[parts[0]] = parts[1]
            }
        }
        return (
            latest.values.filter { $0 == "blocked" }.count,
            latest.values.filter { $0 == "failed" }.count
        )
    }

    private static func countPendingTasks(wt: URL, slug: String) -> Int {
        let dir = wt.appendingPathComponent("planning/tasks/pending")
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return 0 }
        return items.filter { $0.hasPrefix("\(slug)-") && $0.hasSuffix(".md") }.count
    }

    private static func countQuestions(wt: URL, slug: String) -> (blocking: Int, wording: Int) {
        let fm = FileManager.default
        var qPath = wt.appendingPathComponent("planning/questions/\(slug).md")
        if !fm.fileExists(atPath: qPath.path) {
            qPath = wt.appendingPathComponent("planning/QUESTIONS.md")
        }
        guard let text = try? String(contentsOf: qPath, encoding: .utf8) else { return (0, 0) }
        let secs = Arbiter.parseQuestions(text)
        return (
            secs.filter { $0.severity == "blocking" }.count,
            secs.filter { $0.severity == "wording" }.count
        )
    }

    private static func latestReviewVerdict(wt: URL, branch: String) -> (relFile: String, verdict: String) {
        let baseFile = wt.appendingPathComponent("planning/run/base-\(branch.replacingOccurrences(of: "/", with: "-")).review-file")
        guard let rel = (try? String(contentsOf: baseFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rel.isEmpty else { return ("", "") }
        let revURL = wt.appendingPathComponent(rel)
        guard let text = try? String(contentsOf: revURL, encoding: .utf8),
              let firstLine = text.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespaces) else {
            return ("", "")
        }
        let regex = try! NSRegularExpression(pattern: #"^VERDICT:\s*(\S+)"#)
        let ns = firstLine as NSString
        if let m = regex.firstMatch(in: firstLine, range: NSRange(location: 0, length: ns.length)) {
            return (rel, ns.substring(with: m.range(at: 1)))
        }
        return (rel, "")
    }

    /// Resolves the worktree directory for an active parallel run slug, if present.
    public static func worktreeURL(forRun slug: String, startDir: URL? = nil) throws -> URL? {
        try validateSlug(slug)
        let (mainRoot, commonDir) = try getRepoTopology(startDir: startDir)
        let slotsDoc = try reconcileSlots(
            mainRoot: mainRoot,
            commonDir: commonDir,
            slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()])
        )
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        guard let found = slots.first(where: { ($0.value["run"] as? String) == slug }),
              let wtStr = found.value["path"] as? String else {
            return nil
        }
        return URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
    }

    public static func status() throws -> Int32 {
        let (mainRoot, commonDir) = try getRepoTopology()
        let slotsDoc = try reconcileSlots(mainRoot: mainRoot, commonDir: commonDir, slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()]))
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]

        var rows: [[String]] = []
        var freeSlots: [String] = []
        for slotKey in slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
            guard let entry = slots[slotKey] else { continue }
            guard let slug = entry["run"] as? String, !slug.isEmpty, let wtStr = entry["path"] as? String else {
                freeSlots.append(slotKey)
                continue
            }
            let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
            let branch = (entry["branch"] as? String) ?? "auto/\(slug)"
            let meta = loadJSONOrDefault(try runMetaPath(commonDir, slug: slug), defaultVal: [:])
            let stage = (meta["stage"] as? String) ?? "idle"
            let task = (meta["task"] as? String) ?? ""
            let attempt = (meta["attempt"] as? Int) ?? 0
            let alive = (meta["pid"] as? Int).map { PlatformUtils.pidAlive(Int32($0)) } ?? false

            var stageDisplay = stage
            if !task.isEmpty && (stage == "executing" || stage == "running") {
                stageDisplay = "\(stage) (\(task)" + (attempt > 0 ? " #\(attempt)" : "") + ")"
            }
            if alive { stageDisplay += " *" }

            let pending = countPendingTasks(wt: wt, slug: slug)
            let (blocked, failed) = readStatusTSV(wt: wt)
            let (bq, wq) = countQuestions(wt: wt, slug: slug)
            let (_, verdict) = latestReviewVerdict(wt: wt, branch: branch)
            let updated = (meta["updated"] as? String) ?? (entry["updated"] as? String) ?? ""
            let baseBranch = defaultBaseBranch(mainRoot: mainRoot)
            let specSt = DesignerBridge.specSyncStatus(mainRoot: mainRoot, worktree: wt, baseBranch: baseBranch)
            let specCol: String
            if !specSt.aheadOnMain.isEmpty && !specSt.aheadInWorktree.isEmpty {
                specCol = "diverged"
            } else if !specSt.aheadOnMain.isEmpty {
                specCol = "behind(\(specSt.aheadOnMain.count))"
            } else if !specSt.aheadInWorktree.isEmpty {
                specCol = "ahead(\(specSt.aheadInWorktree.count))"
            } else {
                specCol = "synced"
            }

            rows.append([
                slug, slotKey, branch, stageDisplay,
                String(pending), "\(blocked)/\(failed)", "\(bq)b \(wq)w",
                verdict.isEmpty ? "-" : verdict, specCol, humanAge(updated),
            ])
        }

        let dirtyMainSpecs = DesignerBridge.dirtySpecPaths(in: mainRoot)
        if rows.isEmpty {
            print("No active parallel runs.")
            if !freeSlots.isEmpty {
                print("Warm free slot(s): \(freeSlots.joined(separator: ", "))")
            }
            if !dirtyMainSpecs.isEmpty {
                print("Note: uncommitted spec/design changes on \(defaultBaseBranch(mainRoot: mainRoot)): \(dirtyMainSpecs.joined(separator: ", "))")
            }
            return 0
        }

        let color = TerminalStyle.stdoutColorEnabled()
        let headers = ["RUN", "SLOT", "BRANCH", "STAGE", "PENDING", "BLK/FAIL", "QUESTIONS", "REVIEW", "SPECS", "UPDATED"]
        var widths = headers.map(\.count)
        for r in rows {
            for i in 0..<r.count { widths[i] = max(widths[i], r[i].count) }
        }

        func fmt(_ cols: [String], styler: ((Int, String) -> String)? = nil) -> String {
            let lastIdx = cols.count - 1
            let line = (0..<cols.count).map { i in
                let raw = cols[i]
                let styled = styler?(i, raw) ?? raw
                let pad = (i == lastIdx) ? "" : String(repeating: " ", count: max(0, widths[i] - raw.count))
                return styled + pad
            }.joined(separator: "  ")
            return line
        }

        print(fmt(headers) { _, cell in TerminalStyle.bold(cell, enabled: color) })
        print(fmt(widths.map { String(repeating: "-", count: $0) }) { _, cell in TerminalStyle.gray(cell, enabled: color) })
        for r in rows {
            print(fmt(r) { col, cell in
                guard color else { return cell }
                switch col {
                case 0: // RUN
                    return TerminalStyle.cyan(cell, bold: true, enabled: true)
                case 3: // STAGE
                    if cell.hasSuffix(" *") { return TerminalStyle.green(cell, bold: true, enabled: true) }
                    if cell.contains("fail") { return TerminalStyle.red(cell, bold: true, enabled: true) }
                    return cell
                case 5: // BLK/FAIL
                    if cell != "0/0" { return TerminalStyle.red(cell, bold: true, enabled: true) }
                    return TerminalStyle.gray(cell, enabled: true)
                case 6: // QUESTIONS
                    if !cell.hasPrefix("0b") { return TerminalStyle.yellow(cell, bold: true, enabled: true) }
                    return TerminalStyle.gray(cell, enabled: true)
                case 7: // REVIEW
                    if cell == "pass" { return TerminalStyle.green(cell, bold: true, enabled: true) }
                    if cell == "-" { return TerminalStyle.gray(cell, enabled: true) }
                    return TerminalStyle.yellow(cell, bold: true, enabled: true)
                case 8: // SPECS
                    if cell == "synced" { return TerminalStyle.gray(cell, enabled: true) }
                    if cell == "diverged" { return TerminalStyle.red(cell, bold: true, enabled: true) }
                    return TerminalStyle.yellow(cell, bold: true, enabled: true)
                case 9: // UPDATED
                    return TerminalStyle.gray(cell, enabled: true)
                default:
                    return cell
                }
            })
        }
        if !dirtyMainSpecs.isEmpty {
            print("\n" + TerminalStyle.yellow("Note: uncommitted spec/design edits on \(defaultBaseBranch(mainRoot: mainRoot)): \(dirtyMainSpecs.joined(separator: ", "))", bold: true, enabled: color))
        }
        if !freeSlots.isEmpty {
            print("\nWarm free slot(s): \(freeSlots.joined(separator: ", "))  " + TerminalStyle.gray("(* = process running)", enabled: color))
        } else {
            print("\n" + TerminalStyle.gray("(* = process running)", enabled: color))
        }
        return 0
    }

    private static func archiveAndClearRunDir(mainRoot: URL, wt: URL, slug: String) -> URL? {
        let fm = FileManager.default
        let srcRun = wt.appendingPathComponent("planning/run")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: srcRun.path, isDirectory: &isDir), isDir.boolValue else { return nil }

        var archivedPath: URL?
        let runLog = srcRun.appendingPathComponent("run.log")
        if fm.fileExists(atPath: runLog.path) {
            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd-HHmm"
            let stamp = df.string(from: Date())
            let archDir = mainRoot.appendingPathComponent("planning/run/archive/\(stamp)-\(slug)")
            try? fm.createDirectory(at: archDir, withIntermediateDirectories: true)
            try? fm.moveItem(at: runLog, to: archDir.appendingPathComponent("run.log"))
            archivedPath = archDir
            _ = PlanningCleanup.pruneArchives(mainRoot: mainRoot)
        }
        for sub in ["logs", "verdicts", "arbiter"] {
            try? fm.removeItem(at: srcRun.appendingPathComponent(sub))
        }
        if let items = try? fm.contentsOfDirectory(at: srcRun, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent != "archive" {
                var subIsDir: ObjCBool = false
                if PlatformUtils.isSymlink(item) || (fm.fileExists(atPath: item.path, isDirectory: &subIsDir) && !subIsDir.boolValue) {
                    try? fm.removeItem(at: item)
                }
            }
        }
        return archivedPath
    }

    private static func releaseSlot(
        mainRoot: URL,
        commonDir: URL,
        slotsDoc: inout [String: Any],
        slotKey: String,
        slug: String,
        branch: String,
        wt: URL,
        baseBranch: String,
        deleteWorktree: Bool,
        forceBranchDelete: Bool
    ) throws {
        var slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        if deleteWorktree {
            var args = ["worktree", "remove"]
            if forceBranchDelete { args.append("--force") }
            args.append(wt.path)
            _ = try ProcessRunner.git(args, cwd: mainRoot, check: true)
            slots.removeValue(forKey: slotKey)
        } else {
            _ = try ProcessRunner.git(["checkout", "-q", "--detach", baseBranch], cwd: wt, check: true)
            slots[slotKey] = [
                "path": wt.path,
                "run": NSNull(),
                "branch": NSNull(),
                "updated": nowISO(),
            ]
        }
        if branchExists(repoDir: mainRoot, branch: branch) {
            _ = try ProcessRunner.git(["branch", forceBranchDelete ? "-D" : "-d", branch], cwd: mainRoot, check: true)
        }
        try? FileManager.default.removeItem(at: try runMetaPath(commonDir, slug: slug))
        DesignerBridge.removeActiveMirror(mainRoot: mainRoot, slug: slug)
        DesignerBridge.removeBrief(mainRoot: mainRoot, slug: slug)
        slotsDoc["slots"] = slots
        try atomicWriteJSON(slotsDoc, to: try slotsPath(commonDir))
    }

    public static func merge(slug: String, noChecks: Bool, allowUnreviewed: Bool, deleteWorktree: Bool) throws -> Int32 {
        try validateSlug(slug)
        let (mainRoot, commonDir) = try getRepoTopology()
        let myPID = PlatformUtils.currentPID()
        _ = try acquireLock(commonDir: commonDir, stage: "merge", ownerPID: myPID, runID: slug)
        defer { try? releaseLock(commonDir: commonDir, stage: "merge", ownerPID: myPID) }

        var wt: URL!
        var branch = "auto/\(slug)"
        let baseBranch = defaultBaseBranch(mainRoot: mainRoot)
        var slotKey = ""

        guard try acquireLock(commonDir: commonDir, stage: "meta", ownerPID: myPID, runID: slug, timeout: 30.0) else {
            PlatformUtils.writeStderr("error: timed out waiting for slot metadata lock\n")
            return 1
        }
        do {
            defer { try? releaseLock(commonDir: commonDir, stage: "meta", ownerPID: myPID) }
            let slotsDoc = try reconcileSlots(mainRoot: mainRoot, commonDir: commonDir, slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()]))
            let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
            guard let found = slots.first(where: { ($0.value["run"] as? String) == slug }),
                  let wtStr = found.value["path"] as? String else {
                PlatformUtils.writeStderr("error: no active run named '\(slug)'.\n")
                return 1
            }
            slotKey = found.key
            wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
            branch = (found.value["branch"] as? String) ?? "auto/\(slug)"

            let mainBranch = try ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: mainRoot, check: true)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if mainBranch != baseBranch {
                PlatformUtils.writeStderr("error: main checkout (\(mainRoot.path)) is on '\(mainBranch)', expected '\(baseBranch)'. Switch to \(baseBranch) first.\n")
                return 1
            }
            if isTreeDirty(repoDir: mainRoot) {
                PlatformUtils.writeStderr("error: main checkout (\(mainRoot.path)) has uncommitted changes. Commit or stash first.\n")
                return 1
            }
            if isTreeDirty(repoDir: wt) {
                PlatformUtils.writeStderr("error: run '\(slug)' worktree (\(wt.path)) has uncommitted changes.\n")
                return 1
            }

            let pending = countPendingTasks(wt: wt, slug: slug)
            if pending > 0 {
                PlatformUtils.writeStderr("error: run '\(slug)' still has \(pending) pending task(s). Finish them before merging.\n")
                return 1
            }
            let (bq, wq) = countQuestions(wt: wt, slug: slug)
            if bq > 0 {
                PlatformUtils.writeStderr("error: run '\(slug)' has \(bq) open blocking question(s). Run: scripts/run-plan.sh --run \(slug) answer\n")
                return 1
            }

            let (revFile, verdict) = latestReviewVerdict(wt: wt, branch: branch)
            if !allowUnreviewed && verdict != "pass" {
                let detail = revFile.isEmpty ? "no review found" : "\(revFile) (VERDICT: \(verdict))"
                PlatformUtils.writeStderr("error: run '\(slug)' has not passed review (\(detail)). Run `scripts/run-plan.sh --run \(slug) review` or pass --allow-unreviewed.\n")
                return 1
            }
            if wq > 0 {
                print("note: \(wq) wording-only spec note(s) remain in run '\(slug)' (proceeding with merge).")
            }

            // Clean up all ephemeral planning artifacts for this slug on auto/<slug> right before merging
            // so `main` stays spotless while 100% of task/handover/review/QA history remains in branch commits.
            let (cleanedFiles, didCommitCleanup) = try PlanningCleanup.cleanupRunArtifactsBeforeMerge(worktree: wt, slug: slug)

            let mergeRes = try ProcessRunner.git(["merge", "--no-ff", "-m", "Merge run \(slug) (\(branch))", branch], cwd: mainRoot, check: false)
            if !mergeRes.succeeded {
                _ = try? ProcessRunner.git(["merge", "--abort"], cwd: mainRoot, check: false)
                if didCommitCleanup {
                    // Roll back the pre-merge cleanup commit so review/planning artifacts remain intact for retry.
                    _ = try? ProcessRunner.git(["reset", "--hard", "-q", "HEAD~1"], cwd: wt, check: false)
                }
                PlatformUtils.writeStderr(
                    "error: merge conflict merging \(branch) into \(baseBranch).\n"
                    + "Resolve in the worktree first:\n"
                    + "  cd \(wt.path) && git merge \(baseBranch)\n"
                    + "Then re-run: scripts/run-plan.sh merge \(slug)\n"
                )
                return 1
            }
            if !cleanedFiles.isEmpty {
                print("Cleaned up \(cleanedFiles.count) planning artifact(s) for run '\(slug)' before merge (preserved in Git history).")
            }
            print("Merged \(branch) into \(baseBranch).")
        }

        if !noChecks {
            let checkSh = mainRoot.appendingPathComponent("scripts/check.sh")
            if FileManager.default.fileExists(atPath: checkSh.path) && PlatformUtils.isExecutable(checkSh) {
                print("Running post-merge scripts/check.sh on main...")
                let code = try ProcessRunner.runPassthrough(executable: checkSh.path, cwd: mainRoot)
                if code != 0 {
                    PlatformUtils.writeStderr("error: post-merge scripts/check.sh failed on main. Fix on main or revert the merge; slot \(slotKey) (\(branch)) was left intact.\n")
                    return 1
                }
            }
            let uiSh = mainRoot.appendingPathComponent("scripts/ui-test.sh")
            if FileManager.default.fileExists(atPath: uiSh.path) && PlatformUtils.isExecutable(uiSh),
               let uiText = try? String(contentsOf: uiSh, encoding: .utf8),
               uiText.contains("--changed") {
                print("Running post-merge scripts/ui-test.sh --changed HEAD~1 on main...")
                let code = try ProcessRunner.runPassthrough(executable: uiSh.path, arguments: ["--changed", "HEAD~1"], cwd: mainRoot)
                if code != 0 {
                    PlatformUtils.writeStderr("error: post-merge UI tests failed on main. Fix on main or revert the merge; slot \(slotKey) (\(branch)) was left intact.\n")
                    return 1
                }
            }
        }

        guard try acquireLock(commonDir: commonDir, stage: "meta", ownerPID: myPID, runID: slug, timeout: 30.0) else {
            PlatformUtils.writeStderr("error: merged, but the slot is still held. Release it: scripts/run-plan.sh clean \(slug)\n")
            return 1
        }
        defer { try? releaseLock(commonDir: commonDir, stage: "meta", ownerPID: myPID) }

        var slotsDoc = try reconcileSlots(mainRoot: mainRoot, commonDir: commonDir, slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()]))
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        guard let found = slots.first(where: { ($0.value["run"] as? String) == slug }) else {
            print("note: run '\(slug)' was already released.")
            return 0
        }
        slotKey = found.key
        if let arch = archiveAndClearRunDir(mainRoot: mainRoot, wt: wt, slug: slug) {
            print("Archived run.log to \(FileUtilities.relativePath(from: mainRoot, to: arch))")
        }
        try releaseSlot(
            mainRoot: mainRoot,
            commonDir: commonDir,
            slotsDoc: &slotsDoc,
            slotKey: slotKey,
            slug: slug,
            branch: branch,
            wt: wt,
            baseBranch: baseBranch,
            deleteWorktree: deleteWorktree,
            forceBranchDelete: false
        )
        if deleteWorktree {
            print("Removed worktree \(wt.path) and deleted branch \(branch).")
        } else {
            print("Released slot \(slotKey) (\(wt.path)) for reuse and deleted branch \(branch).")
        }
        return 0
    }

    public static func clean(slug: String, deleteWorktree: Bool, force: Bool) throws -> Int32 {
        try validateSlug(slug)
        let (mainRoot, commonDir) = try getRepoTopology()
        let myPID = PlatformUtils.currentPID()
        guard try acquireLock(commonDir: commonDir, stage: "meta", ownerPID: myPID, runID: slug, timeout: 30.0) else {
            PlatformUtils.writeStderr("error: timed out waiting for slot metadata lock\n")
            return 1
        }
        defer { try? releaseLock(commonDir: commonDir, stage: "meta", ownerPID: myPID) }

        var slotsDoc = try reconcileSlots(mainRoot: mainRoot, commonDir: commonDir, slotsDoc: loadJSONOrDefault(try slotsPath(commonDir), defaultVal: ["slots": [String: Any]()]))
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        guard let found = slots.first(where: { ($0.value["run"] as? String) == slug }),
              let wtStr = found.value["path"] as? String else {
            PlatformUtils.writeStderr("error: no active run named '\(slug)'.\n")
            return 1
        }
        let slotKey = found.key
        let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
        let branch = (found.value["branch"] as? String) ?? "auto/\(slug)"
        let baseBranch = defaultBaseBranch(mainRoot: mainRoot)

        if !force && isTreeDirty(repoDir: wt) {
            PlatformUtils.writeStderr("error: run '\(slug)' (\(wt.path)) has uncommitted changes. Commit/stash or pass --force.\n")
            return 1
        }
        if !force && branchExists(repoDir: mainRoot, branch: branch) {
            let merged = (try? ProcessRunner.git(["merge-base", "--is-ancestor", branch, baseBranch], cwd: mainRoot, check: false).succeeded) ?? false
            if !merged {
                PlatformUtils.writeStderr("error: branch '\(branch)' is not merged into '\(baseBranch)'. Merge it first (`scripts/run-plan.sh merge \(slug)`) or pass --force to discard it.\n")
                return 1
            }
        }
        if force && FileManager.default.fileExists(atPath: wt.path) {
            _ = try? ProcessRunner.git(["reset", "--hard", "-q"], cwd: wt, check: false)
            _ = try? ProcessRunner.git(["clean", "-fd", "-q"], cwd: wt, check: false)
        }
        if let arch = archiveAndClearRunDir(mainRoot: mainRoot, wt: wt, slug: slug) {
            print("Archived run.log to \(FileUtilities.relativePath(from: mainRoot, to: arch))")
        }
        try releaseSlot(
            mainRoot: mainRoot,
            commonDir: commonDir,
            slotsDoc: &slotsDoc,
            slotKey: slotKey,
            slug: slug,
            branch: branch,
            wt: wt,
            baseBranch: baseBranch,
            deleteWorktree: deleteWorktree,
            forceBranchDelete: force
        )
        print("Cleaned run '\(slug)' (slot \(slotKey)).")
        return 0
    }

    public static func syncSpecs(slug: String?, all: Bool, force: Bool) throws -> Int32 {
        do {
            let results: [DesignerBridge.SpecSyncResult]
            if all || (slug ?? "").isEmpty {
                results = try DesignerBridge.syncSpecsAll(force: force)
                if results.isEmpty {
                    print("No active parallel runs.")
                    return 0
                }
            } else {
                results = [try DesignerBridge.syncSpecsFromMain(slug: slug!, force: force)]
            }
            for res in results {
                if res.alreadyUpToDate {
                    print("[\(res.slug)] specs already up to date with main.")
                } else {
                    print("[\(res.slug)] synced \(res.syncedFiles.count) file(s) from main (\(res.commitSHA)): \(res.syncedFiles.joined(separator: ", "))")
                }
            }
            return 0
        } catch let err as DesignerBridgeError {
            PlatformUtils.writeStderr("error: \(err)\n")
            return 1
        }
    }

    public static func prune(dryRun: Bool, keepArchives: Int = PlanningCleanup.defaultArchiveRetention) throws -> Int32 {
        let (mainRoot, commonDir) = try getRepoTopology()
        let report = try PlanningCleanup.pruneHistoricalPlanning(
            mainRoot: mainRoot,
            commonDir: commonDir,
            dryRun: dryRun,
            archiveKeep: keepArchives
        )

        let prefix = dryRun ? "[dry-run] Would remove" : "Removed"
        if report.removedPlanningFiles.isEmpty && report.removedArchives.isEmpty {
            print("Nothing to prune — planning/ is already clean.")
        } else {
            if !report.removedPlanningFiles.isEmpty {
                print("\(prefix) \(report.removedPlanningFiles.count) historical planning file(s):")
                let previewLimit = dryRun ? report.removedPlanningFiles.count : min(20, report.removedPlanningFiles.count)
                for p in report.removedPlanningFiles.prefix(previewLimit) {
                    print("  - \(p)")
                }
                if !dryRun && report.removedPlanningFiles.count > previewLimit {
                    print("  ... and \(report.removedPlanningFiles.count - previewLimit) more")
                }
            }
            if !report.removedArchives.isEmpty {
                print("\(prefix) \(report.removedArchives.count) old archive(s) in planning/run/archive/ (keeping last \(max(0, keepArchives))).")
            }
            if !dryRun && !report.removedPlanningFiles.isEmpty {
                print("\nNext: review `git status` and commit the cleanup on \(defaultBaseBranch(mainRoot: mainRoot)).")
            }
        }
        if !report.skippedWithOpenQuestions.isEmpty {
            print("\nSkipped (still have open questions):")
            for s in report.skippedWithOpenQuestions {
                print("  - \(s)")
            }
        }
        return 0
    }
}
