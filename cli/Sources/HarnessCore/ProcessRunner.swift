import Dispatch
import Foundation

public struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var succeeded: Bool { exitCode == 0 }
}

public enum ProcessError: Error, CustomStringConvertible {
    case executableNotFound(String)
    case nonZeroExit(command: String, exitCode: Int32, stderr: String, stdout: String)

    public var description: String {
        switch self {
        case .executableNotFound(let name):
            return "Executable not found: \(name)"
        case .nonZeroExit(let command, let code, let stderr, let stdout):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                : stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(command) failed (exit \(code)): \(detail)"
        }
    }
}

public enum ProcessRunner {
    /// Locate an executable in PATH (or return it directly if it contains a path separator).
    public static func findExecutable(
        _ name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        let fm = FileManager.default
        if name.contains("/") || name.contains("\\") {
            let url = URL(fileURLWithPath: name)
            return fm.isExecutableFile(atPath: url.path) ? url : nil
        }

        #if os(Windows)
        let separator: Character = ";"
        let pathExts = (environment["PATHEXT"] ?? ".EXE;.CMD;.BAT;.COM")
            .split(separator: ";")
            .map { String($0).lowercased() }
        #else
        let separator: Character = ":"
        #endif

        let pathValue = environment["PATH"] ?? environment["Path"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        for rawDir in pathValue.split(separator: separator) {
            let dir = String(rawDir)
            guard !dir.isEmpty else { continue }
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
            #if os(Windows)
            for ext in pathExts {
                let withExt = URL(fileURLWithPath: dir).appendingPathComponent(name + ext)
                if fm.fileExists(atPath: withExt.path) {
                    return withExt
                }
            }
            #endif
        }
        return nil
    }

    /// Run an executable and capture stdout/stderr without pipe deadlocks.
    public static func run(
        executable: String,
        arguments: [String] = [],
        cwd: URL? = nil,
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        check: Bool = false
    ) throws -> ProcessResult {
        let env = environment ?? ProcessInfo.processInfo.environment
        guard let execURL = findExecutable(executable, environment: env) else {
            throw ProcessError.executableNotFound(executable)
        }

        let process = Process()
        process.executableURL = execURL
        process.arguments = arguments
        if let cwd {
            process.currentDirectoryURL = cwd
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdinPipe: Pipe?
        if stdinData != nil {
            let p = Pipe()
            process.standardInput = p
            stdinPipe = p
        } else {
            stdinPipe = nil
        }

        try process.run()

        if let stdinData, let stdinPipe {
            if !stdinData.isEmpty {
                stdinPipe.fileHandleForWriting.write(stdinData)
            }
            try? stdinPipe.fileHandleForWriting.close()
        }

        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let outBox = DataBox()
        let errBox = DataBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        process.waitUntilExit()
        group.wait()

        let stdout = String(decoding: outBox.data, as: UTF8.self)
        let stderr = String(decoding: errBox.data, as: UTF8.self)
        let result = ProcessResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr)

        if check && !result.succeeded {
            let cmd = ([executable] + arguments).joined(separator: " ")
            throw ProcessError.nonZeroExit(command: cmd, exitCode: result.exitCode, stderr: stderr, stdout: stdout)
        }
        return result
    }

    /// Run an executable streaming stdout/stderr directly to the parent terminal.
    public static func runPassthrough(
        executable: String,
        arguments: [String] = [],
        cwd: URL? = nil,
        environment: [String: String]? = nil
    ) throws -> Int32 {
        let env = environment ?? ProcessInfo.processInfo.environment
        guard let execURL = findExecutable(executable, environment: env) else {
            throw ProcessError.executableNotFound(executable)
        }

        let process = Process()
        process.executableURL = execURL
        process.arguments = arguments
        if let cwd {
            process.currentDirectoryURL = cwd
        }
        process.environment = env
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError

        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Run a shell command via /bin/sh -c (POSIX) or cmd.exe /C (Windows).
    public static func runShell(
        _ command: String,
        cwd: URL? = nil,
        environment: [String: String]? = nil,
        passthrough: Bool = false
    ) throws -> ProcessResult {
        #if os(Windows)
        let shell = "cmd.exe"
        let args = ["/C", command]
        #else
        let shell = "/bin/sh"
        let args = ["-c", command]
        #endif
        if passthrough {
            let code = try runPassthrough(executable: shell, arguments: args, cwd: cwd, environment: environment)
            return ProcessResult(exitCode: code, stdout: "", stderr: "")
        }
        return try run(executable: shell, arguments: args, cwd: cwd, environment: environment)
    }

    /// Convenience helper for git commands.
    public static func git(
        _ arguments: [String],
        cwd: URL? = nil,
        environment: [String: String]? = nil,
        check: Bool = true
    ) throws -> ProcessResult {
        try run(executable: "git", arguments: arguments, cwd: cwd, environment: environment, check: check)
    }
}

public enum ShellQuote {
    /// POSIX shlex.quote equivalent.
    public static func quote(_ s: String) -> String {
        if s.isEmpty { return "''" }
        let safe = s.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || scalar == "_" || scalar == "@" || scalar == "%" || scalar == "+"
                || scalar == "=" || scalar == ":" || scalar == "," || scalar == "."
                || scalar == "/" || scalar == "-"
        }
        if safe { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}
