import Foundation
import HarnessCore

/// Discovers the active worktree's Xcode workspace or project path for Reviewer prompts.
public enum ReviewContext {
    private static let skipDirs: Set<String> = [
        ".git", ".harness", ".build", ".swiftpm", "DerivedData", "planning", "docs", "scripts",
    ]

    public static func render(projectRoot: URL) -> String? {
        let root = projectRoot.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        var workspaces: [URL] = []
        var projects: [URL] = []

        func walk(_ dir: URL) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else { return }

            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard vals?.isSymbolicLink != true, vals?.isDirectory == true else { continue }
                let name = item.lastPathComponent
                if skipDirs.contains(name) { continue }
                if name.hasSuffix(".xcworkspace") {
                    workspaces.append(item)
                    continue
                }
                if name.hasSuffix(".xcodeproj") {
                    projects.append(item)
                    continue
                }
                walk(item)
            }
        }

        walk(root)
        guard let target = workspaces.first ?? projects.first else {
            return nil
        }
        return "Xcode workspace path for this run: \(target.path) "
            + "(match this exact path in XcodeListWorkspaces or open it with XcodeOpenWorkspace before calling RenderPreview; "
            + "call XcodeCloseWorkspace afterward if you opened it)."
    }
}

/// Copies Xcode-bundled Apple agent skills into `.agents/skills/`.
public enum UpdateSkills {
    public enum SkillError: Error, CustomStringConvertible {
        case message(String)
        public var description: String {
            switch self {
            case .message(let m): return m
            }
        }
    }

    public static func run(
        projectRoot: URL,
        skills: [String],
        xcodeAppPath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        let fm = FileManager.default
        let xcodeApp: URL
        if let xcodeAppPath, !xcodeAppPath.isEmpty {
            xcodeApp = URL(fileURLWithPath: xcodeAppPath)
        } else {
            let res = try ProcessRunner.run(executable: "xcode-select", arguments: ["-p"], environment: environment, check: true)
            var devPath = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if devPath.hasSuffix("/Contents/Developer") {
                devPath = String(devPath.dropLast("/Contents/Developer".count))
            }
            xcodeApp = URL(fileURLWithPath: devPath)
        }

        let resources = xcodeApp.appendingPathComponent("Contents/PlugIns/IDEIntelligenceChat.framework/Versions/A/Resources")
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resources.path, isDirectory: &isDir), isDir.boolValue else {
            throw SkillError.message("no bundled skills at \(resources.path)")
        }

        let version = readXcodeVersion(xcodeApp: xcodeApp)
        let resourceItems = (try? fm.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)) ?? []

        for skill in skills {
            let template = resources.appendingPathComponent("\(skill).idechatprompttemplate")
            guard fm.fileExists(atPath: template.path) else {
                throw SkillError.message("\(skill) is not bundled in Xcode \(version)")
            }
            let dest = projectRoot.appendingPathComponent(".agents/skills/\(skill)")
            let refsDir = dest.appendingPathComponent("references")
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.createDirectory(at: refsDir, withIntermediateDirectories: true)
            try fm.copyItem(at: template, to: dest.appendingPathComponent("SKILL.md"))

            let prefix = "\(skill)-ref-"
            for item in resourceItems where item.lastPathComponent.hasPrefix(prefix) && item.lastPathComponent.hasSuffix(".md.packaged") {
                var refName = item.lastPathComponent
                refName = String(refName.dropFirst(prefix.count))
                if refName.hasSuffix(".packaged") {
                    refName = String(refName.dropLast(".packaged".count))
                }
                try fm.copyItem(at: item, to: refsDir.appendingPathComponent(refName))
            }
        }

        let versionFile = projectRoot.appendingPathComponent(".agents/skills/XCODE_VERSION")
        try fm.createDirectory(at: versionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "Xcode \(version)\n".write(to: versionFile, atomically: true, encoding: .utf8)
        return "Copied \(skills.joined(separator: " ")) from Xcode \(version). Review with: git diff -- .agents/skills"
    }

    private static func readXcodeVersion(xcodeApp: URL) -> String {
        let plistURL = xcodeApp.appendingPathComponent("Contents/version.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = plist["CFBundleShortVersionString"] as? String else {
            return "unknown"
        }
        return version
    }
}
