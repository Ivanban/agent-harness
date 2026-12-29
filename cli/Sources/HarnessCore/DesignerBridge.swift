import Foundation

public enum DesignerBridgeError: Error, CustomStringConvertible {
    case dirtySpecsOnMain(baseBranch: String, paths: [String])
    case dirtySpecsInWorktree(slug: String, paths: [String])
    case specConflict(slug: String, paths: [String])
    case runNotFound(String)
    case noSpecChangesOnMain(baseBranch: String)
    case questionNotFound(slug: String, target: String)
    case message(String)

    public var description: String {
        switch self {
        case .dirtySpecsOnMain(let baseBranch, let paths):
            return "Uncommitted spec/design edits on '\(baseBranch)': \(paths.joined(separator: ", ")). Commit them on '\(baseBranch)' first (the harness never auto-commits on '\(baseBranch)')."
        case .dirtySpecsInWorktree(let slug, let paths):
            return "Run '\(slug)' worktree has uncommitted spec/design edits: \(paths.joined(separator: ", ")). Commit or stash them first."
        case .specConflict(let slug, let paths):
            return "Spec conflict in run '\(slug)': \(paths.joined(separator: ", ")) were modified on both main and auto/\(slug). Resolve manually or re-run with --force."
        case .runNotFound(let slug):
            return "No active run named '\(slug)'. Run `scripts/run-plan.sh status` to see active runs."
        case .noSpecChangesOnMain(let baseBranch):
            return "No new committed docs/spec/ or docs/design/ changes found on '\(baseBranch)' relative to this run."
        case .questionNotFound(let slug, let target):
            return "Question '\(target)' not found in planning/questions/\(slug).md."
        case .message(let m):
            return m
        }
    }
}

/// Bridges the Designer session (always on `main`) with parallel worktree runs (`auto/<slug>`).
/// Enforces `main` as the single authoritative workspace for functional design & specs:
/// - Guards against uncommitted `docs/spec/` or `docs/design/` edits on `main` (never auto-commits on `main`).
/// - Manages per-run phase briefs (`planning/run/briefs/<slug>.md`).
/// - Mirrors read-only run artifacts (`planning/run/active/<slug>/`) as plain files readable inside IDE sandboxes.
/// - Syncs committed `docs/spec/` and `docs/design/` changes from `main` into active run worktrees.
public enum DesignerBridge {
    public static let specRoots = ["docs/spec", "docs/design"]

    public struct SpecSyncStatus: Sendable, Equatable {
        public let dirtyOnMain: [String]
        public let aheadOnMain: [String]
        public let aheadInWorktree: [String]
        public let overlapping: [String]

        public var isInSync: Bool {
            dirtyOnMain.isEmpty && aheadOnMain.isEmpty && aheadInWorktree.isEmpty
        }
    }

    public struct SpecSyncResult: Sendable, Equatable {
        public let slug: String
        public let syncedFiles: [String]
        public let alreadyUpToDate: Bool
        public let commitSHA: String
    }

    public struct ResolveQuestionResult: Sendable, Equatable {
        public let slug: String
        public let removedTargets: [String]
        public let syncedFiles: [String]
        public let remainingBlocking: Int
        public let remainingWording: Int
    }

    // MARK: - Dirty & Drift Detection

    /// Returns any modified, staged, or untracked paths under `docs/spec/` or `docs/design/`.
    public static func dirtySpecPaths(in repoDir: URL) -> [String] {
        guard let res = try? ProcessRunner.git(
            ["status", "--porcelain", "-uall", "--"] + specRoots,
            cwd: repoDir,
            check: false
        ), res.succeeded else {
            return []
        }
        var out: [String] = []
        for raw in res.stdout.components(separatedBy: "\n") {
            guard raw.count >= 4 else { continue }
            var p = String(raw.dropFirst(3))
            if let arrow = p.range(of: " -> ") { p = String(p[arrow.upperBound...]) }
            if p.hasPrefix("\"") && p.hasSuffix("\"") && p.count >= 2 {
                p = String(p.dropFirst().dropLast())
            }
            let norm = FileUtilities.normalizeRelativePath(p)
            if !norm.isEmpty { out.append(norm) }
        }
        return out.sorted()
    }

    /// Compares `docs/spec/` and `docs/design/` between `baseBranch` and the worktree's `HEAD`.
    public static func specSyncStatus(mainRoot: URL, worktree: URL, baseBranch: String) -> SpecSyncStatus {
        let dirtyMain = dirtySpecPaths(in: mainRoot)

        guard let mbRes = try? ProcessRunner.git(["merge-base", baseBranch, "HEAD"], cwd: worktree, check: false),
              mbRes.succeeded else {
            return SpecSyncStatus(dirtyOnMain: dirtyMain, aheadOnMain: [], aheadInWorktree: [], overlapping: [])
        }
        let mergeBase = mbRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mergeBase.isEmpty else {
            return SpecSyncStatus(dirtyOnMain: dirtyMain, aheadOnMain: [], aheadInWorktree: [], overlapping: [])
        }

        func diffFiles(_ revA: String, _ revB: String) -> [String] {
            guard let res = try? ProcessRunner.git(
                ["diff", "--name-only", revA, revB, "--"] + specRoots,
                cwd: worktree,
                check: false
            ), res.succeeded else {
                return []
            }
            return res.stdout
                .components(separatedBy: "\n")
                .map { FileUtilities.normalizeRelativePath($0) }
                .filter { !$0.isEmpty }
                .sorted()
        }

        let mainChanged = diffFiles(mergeBase, baseBranch)
        let wtChanged = diffFiles(mergeBase, "HEAD")
        let actualDiff = Set(diffFiles("HEAD", baseBranch))

        // Only report files whose content still differs between HEAD and baseBranch.
        let aheadMain = mainChanged.filter { actualDiff.contains($0) }
        let aheadWT = wtChanged.filter { actualDiff.contains($0) }
        let overlap = Set(aheadMain).intersection(aheadWT).sorted()

        return SpecSyncStatus(
            dirtyOnMain: dirtyMain,
            aheadOnMain: aheadMain,
            aheadInWorktree: aheadWT,
            overlapping: overlap
        )
    }

    // MARK: - Per-Run Design Briefs

    public static func briefURL(mainRoot: URL, slug: String) -> URL {
        mainRoot.appendingPathComponent("planning/run/briefs/\(slug).md")
    }

    /// Resolves the phase design brief for a parallel run:
    /// explicit `--brief` > `main/planning/run/briefs/<slug>.md` > `main/planning/run/design-brief.md`.
    public static func resolveBriefSource(mainRoot: URL, slug: String, explicitBrief: String = "") -> URL? {
        let fm = FileManager.default
        if !explicitBrief.isEmpty {
            let url = explicitBrief.hasPrefix("/")
                ? URL(fileURLWithPath: explicitBrief)
                : mainRoot.appendingPathComponent(explicitBrief)
            return url.standardizedFileURL
        }
        let scoped = briefURL(mainRoot: mainRoot, slug: slug)
        if fm.fileExists(atPath: scoped.path) {
            return scoped
        }
        let shared = mainRoot.appendingPathComponent("planning/run/design-brief.md")
        if fm.fileExists(atPath: shared.path) {
            return shared
        }
        return nil
    }

    @discardableResult
    public static func copyBriefToWorktree(
        mainRoot: URL,
        worktree: URL,
        slug: String,
        explicitBrief: String = ""
    ) throws -> Bool {
        let fm = FileManager.default
        guard let src = resolveBriefSource(mainRoot: mainRoot, slug: slug, explicitBrief: explicitBrief) else {
            return false
        }
        guard fm.fileExists(atPath: src.path) else {
            throw DesignerBridgeError.message("Design brief not found: \(src.path)")
        }
        let dst = worktree.appendingPathComponent("planning/run/design-brief.md")
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dst.path) || PlatformUtils.isSymlink(dst) {
            try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: src, to: dst)
        return true
    }

    /// Writes `planning/run/briefs/<slug>.md` on `main` and propagates it if the run's worktree is already allocated.
    public static func writeBrief(
        mainRoot: URL,
        slug: String,
        content: String
    ) throws -> (briefURL: URL, syncedToWorktree: Bool, dirtySpecs: [String]) {
        try RunsManager.validateSlug(slug)
        let dst = briefURL(mainRoot: mainRoot, slug: slug)
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        let normalized = content.hasSuffix("\n") ? content : content + "\n"
        try normalized.write(to: dst, atomically: true, encoding: .utf8)

        var synced = false
        if let wt = try? RunsManager.worktreeURL(forRun: slug, startDir: mainRoot) {
            let wtBrief = wt.appendingPathComponent("planning/run/design-brief.md")
            try? fm.createDirectory(at: wtBrief.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? normalized.write(to: wtBrief, atomically: true, encoding: .utf8)
            synced = true
        }
        let dirty = dirtySpecPaths(in: mainRoot)
        return (dst, synced, dirty)
    }

    public static func removeBrief(mainRoot: URL, slug: String) {
        try? FileManager.default.removeItem(at: briefURL(mainRoot: mainRoot, slug: slug))
    }

    // MARK: - Read-Only Active Run Mirror on `main`

    public static func activeMirrorDir(mainRoot: URL, slug: String) -> URL {
        mainRoot.appendingPathComponent("planning/run/active/\(slug)")
    }

    /// Copies key markdown artifacts from an active parallel run's worktree into
    /// `<mainRoot>/planning/run/active/<slug>/` as plain files (never symlinks) so sandboxed
    /// IDE/chat apps open on `main` can inspect plans, tasks, questions, and reviews directly.
    public static func refreshActiveMirror(mainRoot: URL, commonDir: URL, slug: String) {
        guard !slug.isEmpty else { return }
        let slotsURL = commonDir.appendingPathComponent("harness-runs/slots.json")
        guard let slotsDoc = try? HarnessConfig.loadJSONObject(at: slotsURL),
              let slots = slotsDoc["slots"] as? [String: [String: Any]],
              let found = slots.first(where: { ($0.value["run"] as? String) == slug }),
              let wtStr = found.value["path"] as? String else {
            return
        }

        let fm = FileManager.default
        let wt = URL(fileURLWithPath: wtStr).standardizedFileURL.resolvingSymlinksInPath()
        let branch = (found.value["branch"] as? String) ?? "auto/\(slug)"
        let slotKey = found.key
        let mirror = activeMirrorDir(mainRoot: mainRoot, slug: slug)
        let metaURL = commonDir.appendingPathComponent("harness-runs/runs/\(slug).json")
        let meta = (try? HarnessConfig.loadJSONObject(at: metaURL)) ?? [:]

        try? fm.createDirectory(at: mirror, withIntermediateDirectories: true)

        func mirrorSingleFile(src: URL, dstName: String) {
            let dst = mirror.appendingPathComponent(dstName)
            if fm.fileExists(atPath: src.path) {
                if let data = try? Data(contentsOf: src) {
                    try? data.write(to: dst, options: .atomic)
                }
            } else {
                try? fm.removeItem(at: dst)
            }
        }

        func mirrorDirectory(srcFiles: [URL], dstSubdir: String) {
            let subDir = mirror.appendingPathComponent(dstSubdir)
            if srcFiles.isEmpty {
                try? fm.removeItem(at: subDir)
                return
            }
            try? fm.createDirectory(at: subDir, withIntermediateDirectories: true)
            var keepNames = Set<String>()
            for file in srcFiles {
                let name = file.lastPathComponent
                keepNames.insert(name)
                if let data = try? Data(contentsOf: file) {
                    try? data.write(to: subDir.appendingPathComponent(name), options: .atomic)
                }
            }
            if let existing = try? fm.contentsOfDirectory(at: subDir, includingPropertiesForKeys: nil) {
                for item in existing where !keepNames.contains(item.lastPathComponent) {
                    try? fm.removeItem(at: item)
                }
            }
        }

        // 1. Plan, questions, feedback
        mirrorSingleFile(src: wt.appendingPathComponent("planning/plans/\(slug).md"), dstName: "plan.md")
        mirrorSingleFile(src: wt.appendingPathComponent("planning/questions/\(slug).md"), dstName: "questions.md")
        mirrorSingleFile(src: wt.appendingPathComponent("planning/feedback/\(slug).md"), dstName: "feedback.md")

        // 2. Latest review
        let (revRel, verdict) = latestReviewInfo(wt: wt, slug: slug, branch: branch)
        if !revRel.isEmpty {
            mirrorSingleFile(src: wt.appendingPathComponent(revRel), dstName: "review.md")
        } else {
            try? fm.removeItem(at: mirror.appendingPathComponent("review.md"))
        }

        // 3. Pending tasks for this slug
        let pendingDir = wt.appendingPathComponent("planning/tasks/pending")
        let pendingTasks: [URL] = ((try? fm.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("\(slug)-") && $0.lastPathComponent.hasSuffix(".md") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        mirrorDirectory(srcFiles: pendingTasks, dstSubdir: "tasks")

        // 4. Arbiter reports
        let arbiterDir = wt.appendingPathComponent("planning/run/arbiter")
        let arbiterReports: [URL] = ((try? fm.contentsOfDirectory(at: arbiterDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasSuffix(".md") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        mirrorDirectory(srcFiles: arbiterReports, dstSubdir: "arbiter")

        // 5. Structured meta.json
        let baseBranch = RunsManager.defaultBaseBranch(mainRoot: mainRoot)
        let syncSt = specSyncStatus(mainRoot: mainRoot, worktree: wt, baseBranch: baseBranch)
        let qPath = wt.appendingPathComponent("planning/questions/\(slug).md")
        let qSecs = ((try? String(contentsOf: qPath, encoding: .utf8)).map { Arbiter.parseQuestions($0) }) ?? []
        let blockingCount = qSecs.filter { $0.severity == "blocking" }.count
        let wordingCount = qSecs.filter { $0.severity == "wording" }.count
        let alive = (meta["pid"] as? Int).map { PlatformUtils.pidAlive(Int32($0)) } ?? false

        let mirrorMeta: [String: Any] = [
            "slug": slug,
            "slot": Int(slotKey) ?? 1,
            "branch": branch,
            "worktree": wt.path,
            "stage": (meta["stage"] as? String) ?? "idle",
            "task": (meta["task"] as? String) ?? "",
            "attempt": (meta["attempt"] as? Int) ?? 0,
            "running": alive,
            "updated": RunsManager.nowISO(),
            "pendingTasks": pendingTasks.map(\.lastPathComponent),
            "pendingCount": pendingTasks.count,
            "blockingQuestions": blockingCount,
            "wordingQuestions": wordingCount,
            "latestReview": revRel,
            "reviewVerdict": verdict,
            "specsAheadOnMain": syncSt.aheadOnMain,
            "specsAheadInWorktree": syncSt.aheadInWorktree,
            "specsOutOfSync": !syncSt.aheadOnMain.isEmpty || !syncSt.aheadInWorktree.isEmpty,
        ]
        if let jsonStr = try? PlatformUtils.prettyJSON(mirrorMeta, sortedKeys: true) {
            try? PlatformUtils.atomicWrite(jsonStr, to: mirror.appendingPathComponent("meta.json"))
        }
    }

    public static func removeActiveMirror(mainRoot: URL, slug: String) {
        guard !slug.isEmpty else { return }
        try? FileManager.default.removeItem(at: activeMirrorDir(mainRoot: mainRoot, slug: slug))
    }

    public static func latestReviewInfo(wt: URL, slug: String, branch: String) -> (relFile: String, verdict: String) {
        let fm = FileManager.default
        let baseFile = wt.appendingPathComponent("planning/run/base-\(branch.replacingOccurrences(of: "/", with: "-")).review-file")
        var revRel = ""
        if let rel = (try? String(contentsOf: baseFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rel.isEmpty,
           fm.fileExists(atPath: wt.appendingPathComponent(rel).path) {
            revRel = rel
        } else {
            let revDir = wt.appendingPathComponent("planning/reviews")
            let items = ((try? fm.contentsOfDirectory(at: revDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { url in
                    let n = url.lastPathComponent
                    guard n.hasSuffix(".md") else { return false }
                    return slug.isEmpty || n.contains("-\(slug)-review-")
                }
                .sorted { a, b in
                    let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return da > db
                }
            if let first = items.first {
                revRel = FileUtilities.relativePath(from: wt, to: first)
            }
        }
        guard !revRel.isEmpty,
              let text = try? String(contentsOf: wt.appendingPathComponent(revRel), encoding: .utf8),
              let firstLine = text.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespaces) else {
            return (revRel, "")
        }
        let regex = try! NSRegularExpression(pattern: #"^VERDICT:\s*(\S+)"#)
        let ns = firstLine as NSString
        if let m = regex.firstMatch(in: firstLine, range: NSRange(location: 0, length: ns.length)) {
            return (revRel, ns.substring(with: m.range(at: 1)))
        }
        return (revRel, "")
    }

    // MARK: - Spec Sync (`main` -> Worktree)

    /// Pulls committed `docs/spec/` and `docs/design/` changes from `main` into `auto/<slug>`.
    /// Never modifies or commits on `main`.
    public static func syncSpecsFromMain(
        slug: String,
        force: Bool = false,
        startDir: URL? = nil
    ) throws -> SpecSyncResult {
        try RunsManager.validateSlug(slug)
        let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: startDir)
        let baseBranch = RunsManager.defaultBaseBranch(mainRoot: mainRoot)

        let dirtyMain = dirtySpecPaths(in: mainRoot)
        if !dirtyMain.isEmpty {
            throw DesignerBridgeError.dirtySpecsOnMain(baseBranch: baseBranch, paths: dirtyMain)
        }

        guard let wt = try RunsManager.worktreeURL(forRun: slug, startDir: mainRoot) else {
            throw DesignerBridgeError.runNotFound(slug)
        }

        let dirtyWT = dirtySpecPaths(in: wt)
        if !dirtyWT.isEmpty {
            throw DesignerBridgeError.dirtySpecsInWorktree(slug: slug, paths: dirtyWT)
        }

        let st = specSyncStatus(mainRoot: mainRoot, worktree: wt, baseBranch: baseBranch)
        if !st.overlapping.isEmpty && !force {
            throw DesignerBridgeError.specConflict(slug: slug, paths: st.overlapping)
        }

        if st.aheadOnMain.isEmpty {
            refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: slug)
            return SpecSyncResult(slug: slug, syncedFiles: [], alreadyUpToDate: true, commitSHA: "")
        }

        var synced: [String] = []
        for rel in st.aheadOnMain {
            let existsOnBase = (try? ProcessRunner.git(["cat-file", "-e", "\(baseBranch):\(rel)"], cwd: wt, check: false).succeeded) ?? false
            if existsOnBase {
                _ = try ProcessRunner.git(["checkout", baseBranch, "--", rel], cwd: wt, check: true)
            } else {
                _ = try ProcessRunner.git(["rm", "-q", "--ignore-unmatch", "--", rel], cwd: wt, check: true)
            }
            synced.append(rel)
        }

        let statusOut = try ProcessRunner.git(["status", "--porcelain", "--"] + synced, cwd: wt, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        var commitSHA = ""
        if !statusOut.isEmpty {
            let mainShort = try ProcessRunner.git(["rev-parse", "--short", baseBranch], cwd: mainRoot, check: true)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try ProcessRunner.git(["add", "--"] + synced, cwd: wt, check: true)
            _ = try ProcessRunner.git(
                ["commit", "-q", "-m", "Sync specs from \(baseBranch) (\(mainShort))", "--"] + synced,
                cwd: wt,
                check: true
            )
            commitSHA = try ProcessRunner.git(["rev-parse", "--short", "HEAD"], cwd: wt, check: true)
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: slug)
        return SpecSyncResult(slug: slug, syncedFiles: synced, alreadyUpToDate: synced.isEmpty || commitSHA.isEmpty, commitSHA: commitSHA)
    }

    public static func syncSpecsAll(force: Bool = false, startDir: URL? = nil) throws -> [SpecSyncResult] {
        let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: startDir)
        let baseBranch = RunsManager.defaultBaseBranch(mainRoot: mainRoot)
        let dirtyMain = dirtySpecPaths(in: mainRoot)
        if !dirtyMain.isEmpty {
            throw DesignerBridgeError.dirtySpecsOnMain(baseBranch: baseBranch, paths: dirtyMain)
        }

        let slotsURL = commonDir.appendingPathComponent("harness-runs/slots.json")
        let slotsDoc = (try? HarnessConfig.loadJSONObject(at: slotsURL)) ?? [:]
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        var results: [SpecSyncResult] = []
        for key in slots.keys.sorted(by: { (Int($0) ?? 0) < (Int($1) ?? 0) }) {
            guard let slug = slots[key]?["run"] as? String, !slug.isEmpty else { continue }
            results.append(try syncSpecsFromMain(slug: slug, force: force, startDir: mainRoot))
        }
        return results
    }

    // MARK: - Question Resolution (`main` -> Worktree)

    /// Syncs committed `docs/spec/` changes from `main` into `auto/<slug>` and removes the
    /// resolved question (or all wording notes when `questionTarget == "all-wording"`) from
    /// `planning/questions/<slug>.md`. Never auto-commits on `main`.
    public static func resolveQuestionFromMain(
        slug: String,
        questionTarget: String,
        syncSpecs: Bool = true,
        allowNoSpecChange: Bool = false,
        forceSpecSync: Bool = false,
        startDir: URL? = nil
    ) throws -> ResolveQuestionResult {
        try RunsManager.validateSlug(slug)
        let (mainRoot, commonDir) = try RunsManager.getRepoTopology(startDir: startDir)
        let baseBranch = RunsManager.defaultBaseBranch(mainRoot: mainRoot)

        guard let wt = try RunsManager.worktreeURL(forRun: slug, startDir: mainRoot) else {
            throw DesignerBridgeError.runNotFound(slug)
        }

        let qRel = "planning/questions/\(slug).md"
        let qURL = wt.appendingPathComponent(qRel)
        guard FileManager.default.fileExists(atPath: qURL.path) else {
            throw DesignerBridgeError.questionNotFound(slug: slug, target: questionTarget)
        }

        let qText = try String(contentsOf: qURL, encoding: .utf8)
        let sections = Arbiter.parseQuestions(qText)
        let normTarget = questionTarget.trimmingCharacters(in: .whitespacesAndNewlines)

        let targets: [Arbiter.QuestionSection]
        if normTarget.lowercased() == "all-wording" {
            targets = sections.filter { $0.severity == "wording" }
            if targets.isEmpty {
                throw DesignerBridgeError.message("No wording-only notes found in \(qRel).")
            }
        } else {
            guard let matched = sections.first(where: { $0.heading == normTarget })
                ?? sections.first(where: { $0.qid == normTarget }) else {
                throw DesignerBridgeError.questionNotFound(slug: slug, target: normTarget)
            }
            targets = [matched]
        }

        var syncedFiles: [String] = []
        if syncSpecs {
            let syncRes = try syncSpecsFromMain(slug: slug, force: forceSpecSync, startDir: mainRoot)
            syncedFiles = syncRes.syncedFiles
            if syncedFiles.isEmpty && !allowNoSpecChange {
                throw DesignerBridgeError.noSpecChangesOnMain(baseBranch: baseBranch)
            }
        }

        var removed: [String] = []
        for sec in targets {
            if try Arbiter.removeQuestion(at: qURL, target: sec.heading) {
                removed.append(sec.qid)
            }
        }

        let qDirty = try ProcessRunner.git(["status", "--porcelain", "--", qRel], cwd: wt, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !qDirty.isEmpty {
            let msg = normTarget.lowercased() == "all-wording"
                ? "Apply spec wording notes (synced from \(baseBranch))"
                : "Resolve \(removed.joined(separator: ", ")) (synced from \(baseBranch))"
            _ = try ProcessRunner.git(["add", "--", qRel], cwd: wt, check: true)
            _ = try ProcessRunner.git(["commit", "-q", "-m", msg, "--", qRel], cwd: wt, check: true)
        }

        refreshActiveMirror(mainRoot: mainRoot, commonDir: commonDir, slug: slug)

        let afterText = (try? String(contentsOf: qURL, encoding: .utf8)) ?? ""
        let afterSecs = Arbiter.parseQuestions(afterText)
        return ResolveQuestionResult(
            slug: slug,
            removedTargets: removed,
            syncedFiles: syncedFiles,
            remainingBlocking: afterSecs.filter { $0.severity == "blocking" }.count,
            remainingWording: afterSecs.filter { $0.severity == "wording" }.count
        )
    }
}
