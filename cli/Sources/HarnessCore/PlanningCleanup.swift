import Foundation

/// Automates cleanup of ephemeral `planning/` scaffolding after runs merge into `main`:
/// - On `merge <slug>`, removes all `<slug>` planning artifacts in a final pre-merge commit on `auto/<slug>`
///   (preserving full task/handover/review/QA history in Git while keeping `main` spotless).
/// - Caps `planning/run/archive/` retention to the N most recent runs (default 10).
/// - Provides `prune` to clean already-accumulated historical planning files on `main` without touching active runs
///   and without auto-committing on `main`.
public enum PlanningCleanup {
    public static let defaultArchiveRetention = 10

    public struct PruneReport: Sendable, Equatable {
        public let removedPlanningFiles: [String]
        public let skippedWithOpenQuestions: [String]
        public let removedArchives: [String]
        public let dryRun: Bool
    }

    // MARK: - Per-Run Artifact Discovery & Pre-Merge Cleanup

    /// Collects all committed/tracked planning artifact paths belonging to parallel run `slug`.
    public static func artifactsForRun(in repoDir: URL, slug: String) -> [String] {
        let fm = FileManager.default
        var found = Set<String>()

        func addIfExists(_ rel: String) {
            let url = repoDir.appendingPathComponent(rel)
            if fm.fileExists(atPath: url.path) {
                found.insert(rel)
            }
        }

        // 1. Direct slug-scoped files.
        let planRel = "planning/plans/\(slug).md"
        addIfExists(planRel)
        addIfExists("planning/questions/\(slug).md")
        addIfExists("planning/feedback/\(slug).md")

        // Collect any QA/spike file referenced from the plan file or task files for this slug.
        var referencedQA = Set<String>()
        if let planText = try? String(contentsOf: repoDir.appendingPathComponent(planRel), encoding: .utf8) {
            for line in planText.components(separatedBy: "\n") where line.hasPrefix("QA:") {
                let qa = String(line.dropFirst(3))
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`")))
                if qa.hasPrefix("planning/qa/") { referencedQA.insert(qa) }
            }
        }

        // 2. Completed (and any leftover) task files for this slug.
        let spikeRegex = try! NSRegularExpression(pattern: #"(?m)^Verification:[ \t]*spike[ \t]*\(([^)]*)\)"#)
        for sub in ["planning/tasks/done", "planning/tasks/pending"] {
            let dir = repoDir.appendingPathComponent(sub)
            let items = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasPrefix("\(slug)-") && $0.hasSuffix(".md") }
            for name in items {
                let rel = "\(sub)/\(name)"
                found.insert(rel)
                if let txt = try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) {
                    let ns = txt as NSString
                    for m in spikeRegex.matches(in: txt, range: NSRange(location: 0, length: ns.length)) {
                        let qa = ns.substring(with: m.range(at: 1))
                            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`")))
                        if qa.hasPrefix("planning/qa/") { referencedQA.insert(qa) }
                    }
                }
            }
        }

        // 3. Review files for this slug (`YYYY-MM-DD-<slug>-review-*.md`).
        let revDir = repoDir.appendingPathComponent("planning/reviews")
        for name in ((try? fm.contentsOfDirectory(atPath: revDir.path)) ?? []) {
            if name.hasSuffix(".md") && name.contains("-\(slug)-review-") {
                found.insert("planning/reviews/\(name)")
            }
        }

        // 4. QA / spike files for this slug (prefix-matched or explicitly referenced).
        let qaDir = repoDir.appendingPathComponent("planning/qa")
        for name in ((try? fm.contentsOfDirectory(atPath: qaDir.path)) ?? []) {
            if name.hasSuffix(".md") && name.hasPrefix("\(slug)-") {
                found.insert("planning/qa/\(name)")
            }
        }
        for qaRel in referencedQA {
            addIfExists(qaRel)
        }

        return found.sorted()
    }

    /// Deletes all planning artifacts for `slug` inside `worktree` and records a single commit on `auto/<slug>`
    /// so merging into `main` leaves `main` clean while keeping 100% of the planning history on the branch commits.
    /// Returns `(removedFiles, createdCommit)`.
    @discardableResult
    public static func cleanupRunArtifactsBeforeMerge(
        worktree: URL,
        slug: String
    ) throws -> (removed: [String], committed: Bool) {
        let artifacts = artifactsForRun(in: worktree, slug: slug)
        guard !artifacts.isEmpty else { return ([], false) }

        let fm = FileManager.default
        for rel in artifacts {
            let url = worktree.appendingPathComponent(rel)
            try? fm.removeItem(at: url)
        }

        let st = try ProcessRunner.git(["status", "--porcelain", "--"] + artifacts, cwd: worktree, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !st.isEmpty else { return (artifacts, false) }

        _ = try ProcessRunner.git(["add", "-A", "--"] + artifacts, cwd: worktree, check: true)
        _ = try ProcessRunner.git(
            ["commit", "-q", "-m", "Clean up planning artifacts for run \(slug)", "--"] + artifacts,
            cwd: worktree,
            check: true
        )
        return (artifacts, true)
    }

    // MARK: - Archive Retention (`planning/run/archive/`)

    /// Keeps only the `keep` newest entries inside `<mainRoot>/planning/run/archive/` and deletes older ones.
    @discardableResult
    public static func pruneArchives(
        mainRoot: URL,
        keep: Int = defaultArchiveRetention,
        dryRun: Bool = false
    ) -> [String] {
        let fm = FileManager.default
        let archiveDir = mainRoot.appendingPathComponent("planning/run/archive")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: archiveDir.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let entries = ((try? fm.contentsOfDirectory(
            at: archiveDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []).sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if da != db { return da > db }
            return a.lastPathComponent > b.lastPathComponent
        }

        let effectiveKeep = max(0, keep)
        guard entries.count > effectiveKeep else { return [] }

        var removed: [String] = []
        for old in entries.dropFirst(effectiveKeep) {
            let rel = FileUtilities.relativePath(from: mainRoot, to: old)
            if !dryRun {
                try? fm.removeItem(at: old)
            }
            removed.append(rel)
        }
        return removed
    }

    // MARK: - Historical `planning/` Prune on `main`

    /// Removes already-merged historical planning files on `main` while protecting:
    /// - Any active parallel runs registered in `slots.json`
    /// - Any single-run `PLAN.md` / `FEEDBACK.md` if `planning/tasks/pending/` has pending tasks
    /// - Any questions file that still has open blocking or wording entries
    /// - `planning/QUESTIONS.md`, `planning/tasks/pending/.gitkeep`, and `planning/run/briefs/` / `active/`
    /// Never auto-commits on `main`.
    public static func pruneHistoricalPlanning(
        mainRoot: URL,
        commonDir: URL,
        dryRun: Bool = false,
        archiveKeep: Int = defaultArchiveRetention
    ) throws -> PruneReport {
        let branch = try ProcessRunner.git(["rev-parse", "--abbrev-ref", "HEAD"], cwd: mainRoot, check: true)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if branch.hasPrefix("auto/") {
            throw RunsError.message("Cannot prune while on '\(branch)'. Switch to your base branch (e.g. main) first.")
        }

        let fm = FileManager.default
        let slotsURL = commonDir.appendingPathComponent("harness-runs/slots.json")
        let slotsDoc = (try? HarnessConfig.loadJSONObject(at: slotsURL)) ?? [:]
        let slots = (slotsDoc["slots"] as? [String: [String: Any]]) ?? [:]
        let activeSlugs = Set(slots.values.compactMap { ($0["run"] as? String).flatMap { $0.isEmpty ? nil : $0 } })

        var toRemove: [String] = []
        var skippedQuestions: [String] = []

        func matchesActiveSlugPrefix(_ filename: String) -> Bool {
            activeSlugs.contains { filename.hasPrefix("\($0)-") }
        }

        func matchesActiveReview(_ filename: String) -> Bool {
            activeSlugs.contains { filename.contains("-\($0)-review-") }
        }

        // 1. planning/tasks/done/*.md
        let doneDir = mainRoot.appendingPathComponent("planning/tasks/done")
        for name in ((try? fm.contentsOfDirectory(atPath: doneDir.path)) ?? []).sorted() {
            guard name.hasSuffix(".md"), !matchesActiveSlugPrefix(name) else { continue }
            toRemove.append("planning/tasks/done/\(name)")
        }

        // 2. planning/reviews/*.md
        let revDir = mainRoot.appendingPathComponent("planning/reviews")
        for name in ((try? fm.contentsOfDirectory(atPath: revDir.path)) ?? []).sorted() {
            guard name.hasSuffix(".md"), !matchesActiveReview(name) else { continue }
            toRemove.append("planning/reviews/\(name)")
        }

        // 3. planning/qa/*.md
        let qaDir = mainRoot.appendingPathComponent("planning/qa")
        for name in ((try? fm.contentsOfDirectory(atPath: qaDir.path)) ?? []).sorted() {
            guard name.hasSuffix(".md"), !matchesActiveSlugPrefix(name) else { continue }
            toRemove.append("planning/qa/\(name)")
        }

        // 4. planning/plans/<slug>.md
        let plansDir = mainRoot.appendingPathComponent("planning/plans")
        for name in ((try? fm.contentsOfDirectory(atPath: plansDir.path)) ?? []).sorted() {
            guard name.hasSuffix(".md") else { continue }
            let slug = String(name.dropLast(3))
            if !activeSlugs.contains(slug) {
                toRemove.append("planning/plans/\(name)")
            }
        }

        // 5. planning/questions/<slug>.md (only if inactive AND zero open questions)
        let qDir = mainRoot.appendingPathComponent("planning/questions")
        for name in ((try? fm.contentsOfDirectory(atPath: qDir.path)) ?? []).sorted() {
            guard name.hasSuffix(".md") else { continue }
            let slug = String(name.dropLast(3))
            guard !activeSlugs.contains(slug) else { continue }
            let rel = "planning/questions/\(name)"
            let url = qDir.appendingPathComponent(name)
            let openCount = ((try? String(contentsOf: url, encoding: .utf8)).map { Arbiter.parseQuestions($0).count }) ?? 0
            if openCount > 0 {
                skippedQuestions.append("\(rel) (\(openCount) open question(s))")
            } else {
                toRemove.append(rel)
            }
        }

        // 6. planning/feedback/<slug>.md
        let fbDir = mainRoot.appendingPathComponent("planning/feedback")
        for name in ((try? fm.contentsOfDirectory(atPath: fbDir.path)) ?? []).sorted() {
            guard name.hasSuffix(".md") else { continue }
            let slug = String(name.dropLast(3))
            if !activeSlugs.contains(slug) {
                toRemove.append("planning/feedback/\(name)")
            }
        }

        // 7. Single-run planning/PLAN.md and planning/FEEDBACK.md (only when no single-run tasks are pending)
        let pendingDir = mainRoot.appendingPathComponent("planning/tasks/pending")
        let pendingSingleRunTasks = ((try? fm.contentsOfDirectory(atPath: pendingDir.path)) ?? [])
            .filter { $0.hasSuffix(".md") && !matchesActiveSlugPrefix($0) }
        if pendingSingleRunTasks.isEmpty {
            for rel in ["planning/PLAN.md", "planning/FEEDBACK.md"] {
                if fm.fileExists(atPath: mainRoot.appendingPathComponent(rel).path) {
                    toRemove.append(rel)
                }
            }
        }

        if !dryRun {
            for rel in toRemove {
                try? fm.removeItem(at: mainRoot.appendingPathComponent(rel))
            }
            // Remove now-empty optional parallel subdirs (plans/questions/feedback) cleanly.
            for sub in ["planning/plans", "planning/questions", "planning/feedback"] {
                let dir = mainRoot.appendingPathComponent(sub)
                if let remaining = try? fm.contentsOfDirectory(atPath: dir.path),
                   remaining.filter({ $0 != ".DS_Store" }).isEmpty {
                    try? fm.removeItem(at: dir)
                }
            }
        }

        let removedArchives = pruneArchives(mainRoot: mainRoot, keep: archiveKeep, dryRun: dryRun)
        return PruneReport(
            removedPlanningFiles: toRemove.sorted(),
            skippedWithOpenQuestions: skippedQuestions.sorted(),
            removedArchives: removedArchives,
            dryRun: dryRun
        )
    }
}
