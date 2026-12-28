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

/// TTY-aware ANSI terminal styling helpers.
/// Respects `NO_COLOR`, `CLICOLOR`, `CLICOLOR_FORCE`, `FORCE_COLOR`, and `TERM=dumb`.
/// Uses standard 16-color ANSI codes so output adapts cleanly to the user's terminal theme (Ghostty, iTerm2, etc.).
public enum TerminalStyle {
    public static let reset = "\u{001B}[0m"
    public static let boldCode = "\u{001B}[1m"
    public static let dimCode = "\u{001B}[2m"
    public static let italicCode = "\u{001B}[3m"

    public static let redCode = "\u{001B}[31m"
    public static let greenCode = "\u{001B}[32m"
    public static let yellowCode = "\u{001B}[33m"
    public static let blueCode = "\u{001B}[34m"
    public static let magentaCode = "\u{001B}[35m"
    public static let cyanCode = "\u{001B}[36m"
    public static let grayCode = "\u{001B}[90m"

    public static func isStdoutTTY() -> Bool {
        #if os(Windows)
        return _isatty(1) != 0
        #else
        return isatty(STDOUT_FILENO) != 0
        #endif
    }

    public static func isStderrTTY() -> Bool {
        #if os(Windows)
        return _isatty(2) != 0
        #else
        return isatty(STDERR_FILENO) != 0
        #endif
    }

    public static func shouldUseColor(
        isTTY: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if let noColor = environment["NO_COLOR"], !noColor.isEmpty {
            return false
        }
        if environment["TERM"] == "dumb" {
            return false
        }
        if let force = environment["CLICOLOR_FORCE"], !force.isEmpty, force != "0" {
            return true
        }
        if let force = environment["FORCE_COLOR"], !force.isEmpty, force != "0" {
            return true
        }
        if environment["CLICOLOR"] == "0" {
            return false
        }
        return isTTY
    }

    public static func stdoutColorEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        shouldUseColor(isTTY: isStdoutTTY(), environment: environment)
    }

    public static func stderrColorEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        shouldUseColor(isTTY: isStderrTTY(), environment: environment)
    }

    public static func wrap(_ text: String, _ codes: String..., enabled: Bool) -> String {
        guard enabled, !text.isEmpty, !codes.isEmpty else { return text }
        return codes.joined() + text + reset
    }

    public static func bold(_ text: String, enabled: Bool) -> String {
        wrap(text, boldCode, enabled: enabled)
    }

    public static func dim(_ text: String, enabled: Bool) -> String {
        wrap(text, dimCode, enabled: enabled)
    }

    public static func gray(_ text: String, enabled: Bool) -> String {
        wrap(text, grayCode, enabled: enabled)
    }

    public static func red(_ text: String, bold: Bool = false, enabled: Bool) -> String {
        bold ? wrap(text, boldCode, redCode, enabled: enabled) : wrap(text, redCode, enabled: enabled)
    }

    public static func green(_ text: String, bold: Bool = false, enabled: Bool) -> String {
        bold ? wrap(text, boldCode, greenCode, enabled: enabled) : wrap(text, greenCode, enabled: enabled)
    }

    public static func yellow(_ text: String, bold: Bool = false, enabled: Bool) -> String {
        bold ? wrap(text, boldCode, yellowCode, enabled: enabled) : wrap(text, yellowCode, enabled: enabled)
    }

    public static func blue(_ text: String, bold: Bool = false, enabled: Bool) -> String {
        bold ? wrap(text, boldCode, blueCode, enabled: enabled) : wrap(text, blueCode, enabled: enabled)
    }

    public static func magenta(_ text: String, bold: Bool = false, enabled: Bool) -> String {
        bold ? wrap(text, boldCode, magentaCode, enabled: enabled) : wrap(text, magentaCode, enabled: enabled)
    }

    public static func cyan(_ text: String, bold: Bool = false, enabled: Bool) -> String {
        bold ? wrap(text, boldCode, cyanCode, enabled: enabled) : wrap(text, cyanCode, enabled: enabled)
    }

    // MARK: - Semantic Formatters

    /// Formats a section heading such as `== Build`.
    public static func formatSectionHeader(_ title: String, color: Bool) -> String {
        guard color else { return "== \(title)" }
        return "\(cyan("==", bold: true, enabled: true)) \(bold(title, enabled: true))"
    }

    /// Formats an orchestrator log line (`[HH:mm:ss] [runID] message`) for terminal display.
    /// Always keep disk log files plain text; use this only for terminal output.
    public static func formatOrchestratorLog(
        timestamp: String,
        runID: String,
        message: String,
        color: Bool
    ) -> String {
        let plainPrefix = runID.isEmpty ? "[\(timestamp)]" : "[\(timestamp)] [\(runID)]"
        guard color else { return "\(plainPrefix) \(message)" }

        let styledTime = gray("[\(timestamp)]", enabled: true)
        let styledRun = runID.isEmpty ? "" : " " + cyan("[\(runID)]", bold: true, enabled: true)
        let styledMsg = styleOrchestratorMessage(message)
        return "\(styledTime)\(styledRun) \(styledMsg)"
    }

    /// Formats a notification banner for terminal display.
    public static func formatNotifyBanner(title: String, message: String, color: Bool) -> String {
        guard color else {
            return "\n=== \(title) ===\n\(message)\n"
        }
        let lower = title.lowercased()
        let isError = lower.contains("stop") || lower.contains("fail") || lower.contains("error")
        let isWarn = lower.contains("skip") || lower.contains("question") || lower.contains("block")
        let isGood = lower.contains("ready") || lower.contains("done") || lower.contains("pass") || lower.contains("approv")

        let headerText = "━━━ \(title) ━━━"
        let styledHeader: String
        if isError {
            styledHeader = red(headerText, bold: true, enabled: true)
        } else if isWarn {
            styledHeader = yellow(headerText, bold: true, enabled: true)
        } else if isGood {
            styledHeader = green(headerText, bold: true, enabled: true)
        } else {
            styledHeader = cyan(headerText, bold: true, enabled: true)
        }
        return "\n\(styledHeader)\n\(message)\n"
    }

    /// Formats a file-switch banner for `follow-log`.
    public static func formatLogBanner(label: String, subtitle: String? = nil, color: Bool) -> String {
        let suffix = subtitle.map { " (\($0))" } ?? ""
        guard color else {
            return "\n--- \(label)\(suffix) ---"
        }
        let rule = gray("━━━", enabled: true)
        let styledLabel = cyan(label, bold: true, enabled: true)
        let styledSub = subtitle.map { " " + gray("(\($0))", enabled: true) } ?? ""
        return "\n\(rule) \(styledLabel)\(styledSub) \(rule)"
    }

    /// Styles a plain-text log line (such as `run.log`, `check.log`, or non-JSON runner output).
    public static func formatPlainLogLine(_ line: String, color: Bool) -> String {
        guard color else { return line }

        // Detect orchestrator `run.log` format: `[HH:MM:SS] ...` or `[HH:MM:SS] [slug] ...`
        if line.count >= 11,
           line.first == "[",
           let closeTime = line.firstIndex(of: "]"),
           line.distance(from: line.startIndex, to: closeTime) == 9 {
            let stamp = String(line[line.index(after: line.startIndex)..<closeTime])
            let afterTime = line[line.index(after: closeTime)...]
            if afterTime.hasPrefix(" ") {
                let rest = String(afterTime.dropFirst())
                if rest.hasPrefix("["),
                   let closeRun = rest.firstIndex(of: "]"),
                   rest.index(after: closeRun) < rest.endIndex,
                   rest[rest.index(after: closeRun)] == " " {
                    let runID = String(rest[rest.index(after: rest.startIndex)..<closeRun])
                    let msg = String(rest[rest.index(rest.index(after: closeRun), offsetBy: 1)...])
                    if !runID.contains(" ") {
                        return formatOrchestratorLog(timestamp: stamp, runID: runID, message: msg, color: true)
                    }
                }
                return formatOrchestratorLog(timestamp: stamp, runID: "", message: rest, color: true)
            }
        }

        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("== ") {
            return formatSectionHeader(String(trimmed.dropFirst(3)), color: true)
        }
        if trimmed.hasPrefix("error:") || trimmed.hasPrefix("ERROR:") || trimmed.hasPrefix("FAILED:") || trimmed.hasPrefix("MISSING:") {
            return red(line, bold: true, enabled: true)
        }
        if trimmed.hasPrefix("warning:") || trimmed.hasPrefix("WARNING:") {
            return yellow(line, enabled: true)
        }
        if trimmed.hasPrefix("ok:") || trimmed.hasPrefix("PASS") {
            return green(line, enabled: true)
        }
        if trimmed.hasPrefix("VERDICT: pass") {
            return green(line, bold: true, enabled: true)
        }
        if trimmed.hasPrefix("VERDICT: ") {
            return yellow(line, bold: true, enabled: true)
        }
        return line
    }

    /// Semantic highlighting for orchestrator log message bodies (called only when color is enabled).
    private static func styleOrchestratorMessage(_ message: String) -> String {
        let lower = message.lowercased()

        // Explicit notifications
        if message.hasPrefix("NOTIFY [") {
            return magenta(message, bold: true, enabled: true)
        }

        // Failure / error conditions
        if lower.contains("failed") || lower.contains("error") || lower.hasPrefix("stopped") || lower.contains("forbidden") {
            return red(message, bold: true, enabled: true)
        }

        // Blocked / skipped / waiting / deferred / warnings
        if lower.contains("blocked") || lower.contains("skipped") || lower.contains("deferred")
            || lower.contains("waiting") || lower.contains("parking") || lower.contains("wording")
            || lower.contains("asked for fixes") || lower.contains("needs-developer")
        {
            return yellow(message, enabled: true)
        }

        // Clear successes
        if lower.hasSuffix(" done") || lower.contains(" passed") || lower.contains("approved")
            || lower.contains("committed") || lower.contains("applied ") || lower.contains("resolved")
            || lower.contains("ready to merge")
        {
            return green(message, bold: true, enabled: true)
        }

        // Phase / role prefixes: highlight prefix before `:` or `(` so stages stand out
        let stagePrefixes = [
            "Planning", "Review round", "Spec Arbiter", "Spec Applier",
            "Sign-off", "QA round", "Task ", "Executing", "Testing", "Escalating",
            "Spike gate", "Answering", "Developer:",
        ]
        for prefix in stagePrefixes where message.hasPrefix(prefix) {
            if let colon = message.firstIndex(of: ":") {
                let head = String(message[..<colon])
                let tail = String(message[colon...])
                return blue(head, bold: true, enabled: true) + tail
            }
            return blue(message, bold: true, enabled: true)
        }

        return message
    }
}
