import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(WinSDK)
import WinSDK
#if canImport(ucrt)
import ucrt
#endif
#endif

public enum PlatformUtils {
    public static func writeStderr(_ message: String) {
        FileHandle.standardError.write(Data(message.utf8))
    }

    public static func writeStdout(_ message: String) {
        FileHandle.standardOutput.write(Data(message.utf8))
    }

    public static func flushStdout() {
        #if os(Windows)
        _ = fflush(nil)
        #else
        _ = fflush(stdout)
        #endif
    }
    public static func currentPID() -> Int32 {
        ProcessInfo.processInfo.processIdentifier
    }

    public static func pidAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        #if os(Windows)
        guard let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid)) else {
            return false
        }
        defer { CloseHandle(handle) }
        var exitCode: DWORD = 0
        if GetExitCodeProcess(handle, &exitCode) {
            return exitCode == DWORD(STILL_ACTIVE)
        }
        return false
        #else
        if kill(pid, 0) == 0 {
            return true
        }
        return errno == EPERM
        #endif
    }

    public static func isSymlink(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    public static func readSymlink(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    public static func createSymlink(at linkURL: URL, destination: String) throws {
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: destination)
    }

    public static func isExecutable(_ url: URL) -> Bool {
        #if os(Windows)
        return FileManager.default.fileExists(atPath: url.path)
        #else
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let posix = attrs[.posixPermissions] as? NSNumber else {
            return false
        }
        return (posix.uint16Value & 0o100) != 0
        #endif
    }

    public static func setExecutable(_ url: URL) throws {
        #if !os(Windows)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let current = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: current | 0o111)], ofItemAtPath: url.path)
        #endif
    }

    public static func copyPreservingExecutable(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dst.path) || isSymlink(dst) {
            try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: src, to: dst)
        if isExecutable(src) {
            try setExecutable(dst)
        }
    }

    public static func atomicWrite(_ text: String, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(currentPID()).\(UUID().uuidString.prefix(8)).tmp")
        try Data(text.utf8).write(to: tmp)
        #if os(Windows)
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        try fm.moveItem(at: tmp, to: url)
        #else
        if rename(tmp.path, url.path) != 0 {
            let err = errno
            try? fm.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        #endif
    }

    /// Deterministic pretty-printed JSON (2-space indent, sorted keys, trailing newline, unescaped slashes).
    public static func prettyJSON(_ object: Any, sortedKeys: Bool = true) throws -> String {
        var opts: JSONSerialization.WritingOptions = [.prettyPrinted]
        if sortedKeys { opts.insert(.sortedKeys) }
        opts.insert(.withoutEscapingSlashes)
        let data = try JSONSerialization.data(withJSONObject: object, options: opts)
        guard var str = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "HarnessCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode UTF-8 JSON"])
        }
        // Foundation's prettyPrinted uses " : " around colons on Apple platforms; normalize to ": " like Python json.dumps.
        str = normalizeJSONColons(str)
        if !str.hasSuffix("\n") { str.append("\n") }
        return str
    }

    /// Replace Foundation's `"key" : value` spacing outside strings with `"key": value`.
    private static func normalizeJSONColons(_ json: String) -> String {
        var out = String()
        out.reserveCapacity(json.count)
        let chars = Array(json)
        let n = chars.count
        var i = 0
        var inString = false
        var escaped = false

        while i < n {
            let c = chars[i]
            if inString {
                out.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inString = false
                }
                i += 1
            } else {
                if c == "\"" {
                    inString = true
                    out.append(c)
                    i += 1
                } else if c == " ", i + 2 < n, chars[i + 1] == ":", chars[i + 2] == " " {
                    out.append(": ")
                    i += 3
                } else {
                    out.append(c)
                    i += 1
                }
            }
        }
        return out
    }
}
