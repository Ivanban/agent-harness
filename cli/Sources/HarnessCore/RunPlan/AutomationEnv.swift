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

/// Loads `scripts/automation.env` with POSIX-compatible quoting and `${VAR:-default}` expansion.
public enum AutomationEnvLoader {
    public static func load(
        fileURL: URL,
        baseEnv: [String: String]
    ) -> [String: String] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return baseEnv
        }
        var env = baseEnv
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for rawLine in lines {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let eqIdx = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else { continue }
            let rawVal = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            env[key] = parseValue(rawVal, env: env)
        }
        return env
    }

    private static func parseValue(_ raw: String, env: [String: String]) -> String {
        if raw.isEmpty { return "" }
        if raw.hasPrefix("'") {
            // Single-quoted literal: no variable expansion.
            let body = raw.dropFirst()
            if let endQuote = body.firstIndex(of: "'") {
                return String(body[..<endQuote])
            }
            return String(body)
        }
        if raw.hasPrefix("\"") {
            // Double-quoted: find unescaped closing quote and expand variables.
            var buf = ""
            var i = raw.index(after: raw.startIndex)
            while i < raw.endIndex {
                let c = raw[i]
                if c == "\\" {
                    let nxt = raw.index(after: i)
                    if nxt < raw.endIndex {
                        let nc = raw[nxt]
                        if nc == "\"" || nc == "\\" || nc == "$" || nc == "`" {
                            buf.append(nc)
                        } else {
                            buf.append("\\")
                            buf.append(nc)
                        }
                        i = raw.index(after: nxt)
                        continue
                    }
                }
                if c == "\"" { break }
                buf.append(c)
                i = raw.index(after: i)
            }
            return expandVars(buf, env: env)
        }
        // Unquoted: strip inline `#` comment preceded by whitespace.
        var unquoted = raw
        var idx = unquoted.startIndex
        while idx < unquoted.endIndex {
            if unquoted[idx] == "#", idx > unquoted.startIndex, unquoted[unquoted.index(before: idx)].isWhitespace {
                unquoted = String(unquoted[..<idx]).trimmingCharacters(in: .whitespaces)
                break
            }
            idx = unquoted.index(after: idx)
        }
        return expandVars(unquoted, env: env)
    }

    public static func expandVars(_ input: String, env: [String: String]) -> String {
        let chars = Array(input)
        let n = chars.count
        var out = ""
        var i = 0

        while i < n {
            if chars[i] == "$" {
                if i + 1 < n && chars[i + 1] == "{" {
                    // Find matching `}` accounting for nested `${...}`.
                    var depth = 1
                    var j = i + 2
                    while j < n && depth > 0 {
                        if chars[j] == "$", j + 1 < n, chars[j + 1] == "{" {
                            depth += 1
                            j += 2
                            continue
                        }
                        if chars[j] == "}" { depth -= 1; if depth == 0 { break } }
                        j += 1
                    }
                    if depth == 0 {
                        let inner = String(chars[(i + 2)..<j])
                        out += evalBraceExpr(inner, env: env)
                        i = j + 1
                        continue
                    }
                } else if i + 1 < n && (chars[i + 1].isLetter || chars[i + 1] == "_") {
                    var j = i + 1
                    while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_") {
                        j += 1
                    }
                    let name = String(chars[(i + 1)..<j])
                    out += env[name] ?? ""
                    i = j
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func evalBraceExpr(_ expr: String, env: [String: String]) -> String {
        if let range = expr.range(of: ":-") {
            let name = String(expr[..<range.lowerBound])
            let fallback = String(expr[range.upperBound...])
            if let v = env[name], !v.isEmpty { return v }
            return expandVars(fallback, env: env)
        }
        if let range = expr.range(of: "-") {
            let name = String(expr[..<range.lowerBound])
            let fallback = String(expr[range.upperBound...])
            if let v = env[name] { return v }
            return expandVars(fallback, env: env)
        }
        return env[expr] ?? ""
    }
}

/// Terminal, clipboard, notification, and keep-awake helpers for RunPlan.
public enum TTYIO {
    public static func hasTTY(environment: [String: String]) -> Bool {
        if environment["HARNESS_NON_INTERACTIVE"] == "1" { return false }
        #if os(Windows)
        return _isatty(0) != 0
        #else
        let fd = open("/dev/tty", O_RDWR)
        if fd >= 0 {
            close(fd)
            return true
        }
        return false
        #endif
    }

    public static func printTTY(_ text: String) {
        #if os(Windows)
        PlatformUtils.writeStdout(text)
        PlatformUtils.flushStdout()
        #else
        let fd = open("/dev/tty", O_WRONLY)
        if fd >= 0 {
            defer { close(fd) }
            let data = Data(text.utf8)
            data.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    _ = write(fd, base, data.count)
                }
            }
        } else {
            PlatformUtils.writeStdout(text)
            PlatformUtils.flushStdout()
        }
        #endif
    }

    public static func readLineTTY(prompt: String? = nil) -> String? {
        if let prompt { printTTY(prompt) }
        #if os(Windows)
        return Swift.readLine(strippingNewline: true)
        #else
        let fd = open("/dev/tty", O_RDONLY)
        guard fd >= 0 else { return Swift.readLine(strippingNewline: true) }
        defer { close(fd) }
        var bytes: [UInt8] = []
        var ch: UInt8 = 0
        while true {
            let n = read(fd, &ch, 1)
            if n <= 0 {
                return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
            }
            if ch == 0x0A { // \n
                break
            }
            if ch != 0x0D { // strip \r
                bytes.append(ch)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
        #endif
    }

    public static func copyToClipboard(_ text: String, environment: [String: String]) -> Bool {
        let data = Data(text.utf8)
        #if os(macOS)
        if let res = try? ProcessRunner.run(executable: "pbcopy", environment: environment, stdinData: data) {
            return res.succeeded
        }
        #elseif os(Windows)
        if let res = try? ProcessRunner.run(executable: "clip", environment: environment, stdinData: data) {
            return res.succeeded
        }
        #else
        if let res = try? ProcessRunner.run(executable: "wl-copy", environment: environment, stdinData: data), res.succeeded {
            return true
        }
        if let res = try? ProcessRunner.run(executable: "xclip", arguments: ["-selection", "clipboard"], environment: environment, stdinData: data), res.succeeded {
            return true
        }
        #endif
        return false
    }

    public static func startCaffeinateIfMacOS(environment: [String: String]) {
        #if os(macOS)
        guard let url = ProcessRunner.findExecutable("caffeinate", environment: environment) else { return }
        let p = Process()
        p.executableURL = url
        p.arguments = ["-ims", "-w", String(PlatformUtils.currentPID())]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        #endif
    }
}

/// Executes headless or interactive LLM agent CLI runners.
public enum AgentRunner {
    public static func customCmd(for role: String, env: [String: String]) -> String {
        switch role {
        case "planner":
            return nonEmpty(env["PLANNER_CMD"]) ?? nonEmpty(env["CUSTOM_AGENT_CMD"]) ?? ""
        case "reviewer":
            return nonEmpty(env["REVIEWER_CMD"]) ?? nonEmpty(env["CUSTOM_AGENT_CMD"]) ?? ""
        case "arbiter", "spec_applier", "discuss":
            return nonEmpty(env["ARBITER_CMD"]) ?? nonEmpty(env["CUSTOM_AGENT_CMD"]) ?? ""
        case "executor":
            return nonEmpty(env["EXECUTOR_CMD"]) ?? nonEmpty(env["CUSTOM_AGENT_CMD"]) ?? ""
        case "tester":
            return nonEmpty(env["TESTER_CMD"]) ?? nonEmpty(env["CUSTOM_AGENT_CMD"]) ?? ""
        case "escalation":
            return nonEmpty(env["ESCALATION_CMD"]) ?? nonEmpty(env["EXECUTOR_CMD"]) ?? nonEmpty(env["CUSTOM_AGENT_CMD"]) ?? ""
        default:
            return nonEmpty(env["CUSTOM_AGENT_CMD"]) ?? ""
        }
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    /// Streams combined stdout + stderr live to `logURL` so `harness follow-log` can tail it in real time.
    public static func runHeadless(
        role: String,
        runner: String,
        model: String,
        logURL: URL,
        prompt: String,
        tools: String,
        settingsFile: URL?,
        cwd: URL,
        env: [String: String]
    ) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = fm.createFile(atPath: logURL.path, contents: nil)

        var execName = ""
        var args: [String] = []
        var runEnv = env
        // Always mark automated headless child sessions so Designer-only MCP tools stay disabled.
        runEnv["HARNESS_HEADLESS"] = "1"
        runEnv["HARNESS_AGENT_ROLE"] = role

        switch runner {
        case "claude":
            execName = "claude"
            args = ["-p", prompt, "--model", model]
            if role != "arbiter" {
                args.append(contentsOf: ["--permission-mode", "acceptEdits"])
            }
            if !tools.isEmpty {
                args.append(contentsOf: ["--allowedTools", tools])
            }
            if let settingsFile, fm.fileExists(atPath: settingsFile.path) {
                args.append(contentsOf: ["--settings", settingsFile.path])
            }
            args.append(contentsOf: ["--output-format", "stream-json", "--verbose"])

        case "opencode":
            execName = "opencode"
            if role == "executor" || role == "tester" {
                args = ["run", "--agent", role, "--model", model, prompt]
            } else {
                args = ["run", "--model", model, prompt]
            }

        case "agy":
            execName = "agy"
            switch role {
            case "arbiter":
                args = ["-p", prompt, "--model", model, "--mode=default", "--output-format", "stream-json"]
            case "planner", "spec_applier":
                args = ["-p", prompt, "--model", model, "--mode=accept-edits", "--output-format", "stream-json"]
            default:
                args = ["-p", prompt, "--model", model, "--mode=auto", "--sandbox", "--output-format", "stream-json"]
            }

        case "gemini":
            execName = "gemini"
            if role == "arbiter" {
                args = ["-p", prompt, "--model", model, "--output-format", "stream-json"]
            } else {
                args = ["-p", prompt, "--model", model, "--approval-mode", "auto_edit", "--output-format", "stream-json"]
            }

        case "codex":
            execName = "codex"
            if role == "arbiter" {
                args = ["exec", "--model", model, "--sandbox", "read-only", prompt]
            } else {
                args = ["exec", "--model", model, "--full-auto", prompt]
            }

        case "custom":
            let cmd = customCmd(for: role, env: env)
            if cmd.isEmpty {
                let msg = "error: \(role) runner is \"custom\" but no \(role.uppercased())_CMD or CUSTOM_AGENT_CMD is set in scripts/automation.env\n"
                try? msg.write(to: logURL, atomically: true, encoding: .utf8)
                return false
            }
            #if os(Windows)
            execName = "cmd.exe"
            args = ["/C", cmd]
            #else
            execName = "/bin/sh"
            args = ["-c", cmd]
            #endif
            runEnv["HARNESS_AGENT_ROLE"] = role
            runEnv["HARNESS_AGENT_MODEL"] = model
            runEnv["HARNESS_AGENT_PROMPT"] = prompt
            runEnv["HARNESS_AGENT_TOOLS"] = tools
            runEnv["HARNESS_AGENT_SETTINGS"] = settingsFile?.path ?? ""
            runEnv["HARNESS_AGENT_INTERACTIVE"] = "0"

        default:
            let msg = "error: unsupported runner \"\(runner)\" for role \"\(role)\" (supported: claude, opencode, agy, gemini, codex, custom)\n"
            try? msg.write(to: logURL, atomically: true, encoding: .utf8)
            return false
        }

        guard let execURL = ProcessRunner.findExecutable(execName, environment: runEnv) else {
            let msg = "error: executable '\(execName)' not found in PATH\n"
            try? msg.write(to: logURL, atomically: true, encoding: .utf8)
            return false
        }

        guard let logHandle = try? FileHandle(forWritingTo: logURL) else {
            return false
        }
        defer { try? logHandle.close() }

        let process = Process()
        process.executableURL = execURL
        process.arguments = args
        process.currentDirectoryURL = cwd
        process.environment = runEnv
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            try? ("error: failed to launch \(execName): \(error)\n").write(to: logURL, atomically: true, encoding: .utf8)
            return false
        }
    }

    public static func runInteractive(
        role: String,
        runner: String,
        model: String,
        prompt: String,
        settingsFile: URL?,
        harnessRelDir: String,
        cwd: URL,
        env: [String: String]
    ) -> Bool {
        var execName = ""
        var args: [String] = []
        var runEnv = env
        // Keep inline discuss/spec-editor sessions isolated from Designer control MCP tools,
        // matching `.claude/spec-editor-settings.json` for non-Claude runners (agy, opencode, etc.).
        runEnv["HARNESS_HEADLESS"] = "1"
        runEnv["HARNESS_AGENT_ROLE"] = role

        switch runner {
        case "claude":
            if let settingsFile, !FileManager.default.fileExists(atPath: settingsFile.path) {
                TTYIO.printTTY("Missing \(settingsFile.path) — run: \(harnessRelDir)/bin/harness sync\n")
                return false
            }
            execName = "claude"
            args = ["--model", model]
            if let settingsFile { args.append(contentsOf: ["--settings", settingsFile.path]) }
            args.append(prompt)
        case "agy":
            execName = "agy"
            args = ["-i", prompt, "--model", model]
        case "gemini":
            execName = "gemini"
            args = ["-i", prompt, "--model", model]
        case "opencode":
            execName = "opencode"
            args = ["--model", model, "--prompt", prompt]
        case "codex":
            execName = "codex"
            args = ["--model", model, prompt]
        case "custom":
            let cmd = customCmd(for: role, env: env)
            if cmd.isEmpty {
                TTYIO.printTTY("error: runner is \"custom\" but no ARBITER_CMD or CUSTOM_AGENT_CMD is set\n")
                return false
            }
            #if os(Windows)
            execName = "cmd.exe"
            args = ["/C", cmd]
            #else
            execName = "/bin/sh"
            args = ["-c", cmd]
            #endif
            runEnv["HARNESS_AGENT_ROLE"] = role
            runEnv["HARNESS_AGENT_MODEL"] = model
            runEnv["HARNESS_AGENT_PROMPT"] = prompt
            runEnv["HARNESS_AGENT_TOOLS"] = ""
            runEnv["HARNESS_AGENT_SETTINGS"] = settingsFile?.path ?? ""
            runEnv["HARNESS_AGENT_INTERACTIVE"] = "1"
        default:
            TTYIO.printTTY("error: unsupported interactive runner \"\(runner)\"\n")
            return false
        }

        guard let execURL = ProcessRunner.findExecutable(execName, environment: runEnv) else {
            TTYIO.printTTY("error: executable '\(execName)' not found in PATH\n")
            return false
        }

        let process = Process()
        process.executableURL = execURL
        process.arguments = args
        process.currentDirectoryURL = cwd
        process.environment = runEnv

        #if !os(Windows)
        let ttyRead = open("/dev/tty", O_RDONLY)
        let ttyWrite = open("/dev/tty", O_WRONLY)
        let inHandle = ttyRead >= 0 ? FileHandle(fileDescriptor: ttyRead, closeOnDealloc: true) : FileHandle.standardInput
        let outHandle = ttyWrite >= 0 ? FileHandle(fileDescriptor: ttyWrite, closeOnDealloc: true) : FileHandle.standardOutput
        process.standardInput = inHandle
        process.standardOutput = outHandle
        process.standardError = outHandle
        #else
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        #endif

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
