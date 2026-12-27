import Foundation
import HarnessCore

/// Assigns an isolated iOS Simulator (and capped UI_TEST_WORKERS) per parallel harness slot.
public enum SlotEnv {
    public struct Result: Sendable {
        public let lines: [String]
    }

    private struct RuntimesPayload: Decodable {
        struct Runtime: Decodable {
            let identifier: String
            let isAvailable: Bool?
        }
        let runtimes: [Runtime]?
    }

    private struct DevicesPayload: Decodable {
        struct Device: Decodable {
            let udid: String?
            let name: String?
            let isAvailable: Bool?
            let state: String?
        }
        let devices: [String: [Device]]?
    }

    private struct DeviceTypesPayload: Decodable {
        struct DeviceType: Decodable {
            let identifier: String
            let name: String
        }
        let devicetypes: [DeviceType]?
    }

    public static func evaluate(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Result {
        let slot = (environment["HARNESS_SLOT"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slot.isEmpty else { return Result(lines: []) }

        let slots = max(1, Int((environment["HARNESS_SLOTS"] ?? "1").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1)
        let rawProject = (environment["HARNESS_PROJECT_NAME"] ?? "Harness").trimmingCharacters(in: .whitespacesAndNewlines)
        let project = sanitizeProjectName(rawProject.isEmpty ? "Harness" : rawProject)
        let wantIOS = parseDigits(environment["IOS_VERSION"] ?? "27")
        let simName = "\(project)-Slot-\(slot)"

        let basePref = (environment["SIMULATOR_BASE"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let baseCandidates = ([basePref, "iPhone 18 Pro", "iPhone 17 Pro", "iPhone 17"]).filter { !$0.isEmpty }
        let autoWorkers = (environment["HARNESS_AUTO_UI_WORKERS"] ?? "") == "1"

        func workerLines() -> [String] {
            if let w = computeUIWorkers(slots: slots, autoWorkers: autoWorkers, environment: environment) {
                return [
                    "export UI_TEST_WORKERS=\(ShellQuote.quote(String(w)))",
                    "export HARNESS_AUTO_UI_WORKERS=1",
                ]
            } else if autoWorkers {
                return ["unset UI_TEST_WORKERS HARNESS_AUTO_UI_WORKERS"]
            }
            return []
        }

        // Preserve pinned SIMULATOR_UDID.
        if let pinned = environment["SIMULATOR_UDID"]?.trimmingCharacters(in: .whitespacesAndNewlines), !pinned.isEmpty {
            return Result(lines: workerLines())
        }

        let rtRes = try ProcessRunner.run(
            executable: "xcrun",
            arguments: ["simctl", "list", "runtimes", "available", "-j"],
            environment: environment,
            check: true
        )
        let devRes = try ProcessRunner.run(
            executable: "xcrun",
            arguments: ["simctl", "list", "devices", "available", "-j"],
            environment: environment,
            check: true
        )

        let rtPayload = try JSONDecoder().decode(RuntimesPayload.self, from: Data(rtRes.stdout.utf8))
        let devPayload = try JSONDecoder().decode(DevicesPayload.self, from: Data(devRes.stdout.utf8))

        guard let runtimeId = chooseRuntime(rtPayload.runtimes ?? [], wantIOS: wantIOS) else {
            let wantStr = wantIOS.isEmpty ? "any" : wantIOS.map(String.init).joined(separator: ".")
            throw SlotEnvError.message("no available iOS \(wantStr) simulator runtime found")
        }

        var udid = findExistingSlotDevice(devPayload.devices ?? [:], runtimeId: runtimeId, simName: simName)
        if udid == nil {
            let dtRes = try ProcessRunner.run(
                executable: "xcrun",
                arguments: ["simctl", "list", "devicetypes", "-j"],
                environment: environment,
                check: true
            )
            let dtPayload = try JSONDecoder().decode(DeviceTypesPayload.self, from: Data(dtRes.stdout.utf8))
            guard let dtId = pickDeviceType(dtPayload.devicetypes ?? [], baseCandidates: baseCandidates) else {
                throw SlotEnvError.message("no iPhone simulator device type found")
            }
            let created = try ProcessRunner.run(
                executable: "xcrun",
                arguments: ["simctl", "create", simName, dtId, runtimeId],
                environment: environment,
                check: true
            )
            udid = created.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var lines = [
            "export SIMULATOR=\(ShellQuote.quote(simName))",
            "export SIMULATOR_UDID=\(ShellQuote.quote(udid ?? ""))",
        ]
        lines.append(contentsOf: workerLines())
        return Result(lines: lines)
    }

    /// Picks an available iPhone simulator matching `iosVersion` / `preferred` / `pinnedUDID`.
    /// Prints `udid|name|version` for `scripts/test.sh`.
    public static func pickSimulator(
        iosVersion: String,
        preferred: String,
        pinnedUDID: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        let devRes = try ProcessRunner.run(
            executable: "xcrun",
            arguments: ["simctl", "list", "devices", "available", "-j"],
            environment: environment,
            check: true
        )
        let payload = try JSONDecoder().decode(DevicesPayload.self, from: Data(devRes.stdout.utf8))
        let devicesByRt = payload.devices ?? [:]

        if !pinnedUDID.isEmpty {
            for (key, devices) in devicesByRt {
                let verStr = parseIOSVersion(key).map { $0.map(String.init).joined(separator: ".") } ?? "unknown"
                for d in devices where (d.isAvailable ?? true) && d.udid == pinnedUDID {
                    return "\(d.udid ?? pinnedUDID)|\(d.name ?? "")|\(verStr)"
                }
            }
            throw SlotEnvError.message("pinned SIMULATOR_UDID=\(pinnedUDID) not found or unavailable")
        }

        let want = parseDigits(iosVersion)
        var runtimes: [(ver: [Int], verStr: String, iphones: [DevicesPayload.Device])] = []
        for (key, devices) in devicesByRt {
            guard let ver = parseIOSVersion(key) else { continue }
            if !want.isEmpty {
                guard ver.count >= want.count, Array(ver.prefix(want.count)) == want else { continue }
            }
            let iphones = devices.filter { ($0.isAvailable ?? true) && ($0.name ?? "").hasPrefix("iPhone") }
            if !iphones.isEmpty {
                runtimes.append((ver, ver.map(String.init).joined(separator: "."), iphones))
            }
        }
        guard !runtimes.isEmpty else {
            throw SlotEnvError.message("no iPhone simulator with iOS \(iosVersion) is installed")
        }
        runtimes.sort { compareVersion($0.ver, $1.ver) }
        let chosenRt = runtimes[0]
        let matches = chosenRt.iphones.filter { $0.name == preferred }
        let pool = matches.isEmpty ? chosenRt.iphones : matches
        let chosen = pool.first(where: { $0.state == "Booted" }) ?? pool[0]
        return "\(chosen.udid ?? "")|\(chosen.name ?? "")|\(chosenRt.verStr)"
    }

    public enum SlotEnvError: Error, CustomStringConvertible {
        case message(String)
        public var description: String {
            switch self {
            case .message(let m): return m
            }
        }
    }

    private static func sanitizeProjectName(_ name: String) -> String {
        let regex = try! NSRegularExpression(pattern: #"[^A-Za-z0-9._-]+"#)
        let range = NSRange(name.startIndex..., in: name)
        return regex.stringByReplacingMatches(in: name, range: range, withTemplate: "-")
    }

    private static func parseDigits(_ s: String) -> [Int] {
        let regex = try! NSRegularExpression(pattern: #"\d+"#)
        let range = NSRange(s.startIndex..., in: s)
        return regex.matches(in: s, range: range).compactMap { m in
            Range(m.range, in: s).flatMap { Int(s[$0]) }
        }
    }

    private static func parseIOSVersion(_ runtimeId: String) -> [Int]? {
        let regex = try! NSRegularExpression(pattern: #"iOS[- ](\d+(?:[-.]\d+)*)$"#)
        let range = NSRange(runtimeId.startIndex..., in: runtimeId)
        guard let match = regex.firstMatch(in: runtimeId, range: range),
              let verRange = Range(match.range(at: 1), in: runtimeId) else {
            return nil
        }
        return parseDigits(String(runtimeId[verRange]))
    }

    private static func compareVersion(_ a: [Int], _ b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }

    private static func chooseRuntime(_ runtimes: [RuntimesPayload.Runtime], wantIOS: [Int]) -> String? {
        var candidates: [(ver: [Int], id: String)] = []
        for rt in runtimes {
            guard rt.isAvailable ?? true else { continue }
            guard let ver = parseIOSVersion(rt.identifier) else { continue }
            if !wantIOS.isEmpty {
                guard ver.count >= wantIOS.count, Array(ver.prefix(wantIOS.count)) == wantIOS else {
                    continue
                }
            }
            candidates.append((ver, rt.identifier))
        }
        candidates.sort { compareVersion($0.ver, $1.ver) }
        return candidates.first?.id
    }

    private static func findExistingSlotDevice(
        _ devicesByRt: [String: [DevicesPayload.Device]],
        runtimeId: String,
        simName: String
    ) -> String? {
        for dev in devicesByRt[runtimeId] ?? [] {
            if (dev.isAvailable ?? true) && dev.name == simName {
                return dev.udid
            }
        }
        return nil
    }

    private static func pickDeviceType(
        _ deviceTypes: [DeviceTypesPayload.DeviceType],
        baseCandidates: [String]
    ) -> String? {
        let iphones = deviceTypes.filter { $0.name.hasPrefix("iPhone") }
        for pref in baseCandidates {
            if let hit = iphones.first(where: { $0.name == pref }) {
                return hit.identifier
            }
        }
        return iphones.first?.identifier
    }

    private static func computeUIWorkers(
        slots: Int,
        autoWorkers: Bool,
        environment: [String: String]
    ) -> Int? {
        if let existing = environment["UI_TEST_WORKERS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty,
           !autoWorkers {
            return nil
        }
        if slots <= 1 { return nil }
        let total: Int
        if let cpuRes = try? ProcessRunner.run(executable: "sysctl", arguments: ["-n", "hw.ncpu"], environment: environment),
           let memRes = try? ProcessRunner.run(executable: "sysctl", arguments: ["-n", "hw.memsize"], environment: environment),
           let ncpu = Int(cpuRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)),
           let memBytes = UInt64(memRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) {
            let ramGB = max(1, Int(memBytes / (1024 * 1024 * 1024)))
            total = min(max(1, ncpu / 3), max(1, ramGB / 8), 6)
        } else {
            total = 2
        }
        return max(1, total / slots)
    }
}
