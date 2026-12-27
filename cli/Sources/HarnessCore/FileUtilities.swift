import Foundation

public enum FileUtilities {
    /// Walk one or more files or directories deterministically (sorted lexicographically).
    public static func walkFiles(
        roots: [URL],
        skipDirNames: Set<String> = [".git", ".build", "DerivedData"],
        allowedExtensions: Set<String>? = nil,
        excludeSuffixes: [String] = []
    ) -> [URL] {
        let fm = FileManager.default
        var results: [URL] = []

        func matchesFile(_ url: URL) -> Bool {
            let name = url.lastPathComponent
            if let exts = allowedExtensions {
                guard exts.contains(url.pathExtension) else { return false }
            }
            for suffix in excludeSuffixes {
                if name.hasSuffix(suffix) { return false }
            }
            return true
        }

        func walkDir(_ dir: URL) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else { return }

            let sorted = items.sorted { $0.lastPathComponent < $1.lastPathComponent }
            var subdirs: [URL] = []
            for item in sorted {
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                if values?.isDirectory == true {
                    if !skipDirNames.contains(item.lastPathComponent) {
                        subdirs.append(item)
                    }
                } else if matchesFile(item) {
                    results.append(item)
                }
            }
            for sub in subdirs {
                walkDir(sub)
            }
        }

        for root in roots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                walkDir(root)
            } else if matchesFile(root) {
                results.append(root)
            }
        }
        return results
    }

    public static func resolveRepoRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        cwd: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    ) -> URL {
        if let envRoot = environment["HARNESS_PROJECT_ROOT"], !envRoot.isEmpty {
            return URL(fileURLWithPath: envRoot).standardizedFileURL.resolvingSymlinksInPath()
        }
        if let res = try? ProcessRunner.git(["rev-parse", "--show-toplevel"], cwd: cwd, environment: environment, check: false),
           res.succeeded {
            let top = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !top.isEmpty {
                return URL(fileURLWithPath: top).standardizedFileURL.resolvingSymlinksInPath()
            }
        }
        return cwd.standardizedFileURL.resolvingSymlinksInPath()
    }

    public static func relativePath(from base: URL, to target: URL) -> String {
        let baseComps = base.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let targetComps = target.standardizedFileURL.resolvingSymlinksInPath().pathComponents

        var i = 0
        while i < baseComps.count && i < targetComps.count && baseComps[i] == targetComps[i] {
            i += 1
        }
        let upCount = baseComps.count - i
        let down = targetComps[i...]
        var parts = Array(repeating: "..", count: upCount)
        parts.append(contentsOf: down)
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    public static func normalizeRelativePath(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while p.hasPrefix("./") {
            p.removeFirst(2)
        }
        while p.hasPrefix("/") {
            p.removeFirst()
        }
        return p
    }
}

/// Pure-Swift SHA-256 implementation (cross-platform: macOS, Linux static musl, Windows).
public enum SHA256 {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    public static func hex(data: Data) -> String {
        var bytes = [UInt8](data)
        let bitLength = UInt64(bytes.count) &* 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 {
            bytes.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            bytes.append(UInt8((bitLength >> shift) & 0xFF))
        }

        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: bytes.count, by: 64) {
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] = (UInt32(bytes[j]) << 24)
                    | (UInt32(bytes[j + 1]) << 16)
                    | (UInt32(bytes[j + 2]) << 8)
                    | UInt32(bytes[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h0, b = h1, c = h2, d = h3
            var e = h4, f = h5, g = h6, h = h7

            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj

                h = g; g = f; f = e
                e = d &+ temp1
                d = c; c = b; b = a
                a = temp1 &+ temp2
            }

            h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d
            h4 = h4 &+ e; h5 = h5 &+ f; h6 = h6 &+ g; h7 = h7 &+ h
        }

        let words = [h0, h1, h2, h3, h4, h5, h6, h7]
        let hexChars = Array("0123456789abcdef")
        var out = String()
        out.reserveCapacity(64)
        for word in words {
            for shift in stride(from: 28, through: 0, by: -4) {
                out.append(hexChars[Int((word >> shift) & 0xF)])
            }
        }
        return out
    }

    public static func hex(string: String) -> String {
        hex(data: Data(string.utf8))
    }

    public static func hex(fileAt url: URL) throws -> String {
        hex(data: try Data(contentsOf: url))
    }

    @inline(__always)
    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }
}
