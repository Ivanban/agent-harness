import Foundation
import Testing
@testable import HarnessCore
@testable import IOSKit

@Suite("IOSKit SlotEnv")
struct SlotEnvTests {
    @Test func createsAndReusesSimulatorsAndScalesWorkers() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("slot-env-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        let fakeBin = tmp.appendingPathComponent("fakebin")
        try fm.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let createdLog = tmp.appendingPathComponent("sim-created.log")

        let mockXcrun = fakeBin.appendingPathComponent("xcrun")
        try """
        #!/bin/sh
        case "$*" in
          "simctl list runtimes available -j")
            printf '{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-27-3","isAvailable":true}]}\\n'
            ;;
          "simctl list devices available -j")
            printf '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-3":[{"udid":"UDID-EXISTING-SLOT-2","name":"Timall-Slot-2","isAvailable":true}]}}\\n'
            ;;
          "simctl list devicetypes -j")
            printf '{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro","name":"iPhone 18 Pro"}]}\\n'
            ;;
          "simctl create "*)
            shift 2
            printf '%s|%s|%s\\n' "$1" "$2" "$3" >> "\(createdLog.path)"
            printf 'UDID-CREATED-SLOT-1\\n'
            ;;
          *)
            exit 2
            ;;
        esac
        """.write(to: mockXcrun, atomically: true, encoding: .utf8)
        try PlatformUtils.setExecutable(mockXcrun)

        var baseEnv = ProcessInfo.processInfo.environment
        baseEnv["PATH"] = "\(fakeBin.path):\(baseEnv["PATH"] ?? "/usr/bin:/bin")"
        baseEnv["HARNESS_PROJECT_NAME"] = "Timall"
        baseEnv["HARNESS_SLOTS"] = "2"
        baseEnv.removeValue(forKey: "SIMULATOR_UDID")
        baseEnv.removeValue(forKey: "UI_TEST_WORKERS")
        baseEnv.removeValue(forKey: "HARNESS_AUTO_UI_WORKERS")

        // Slot 1 does not exist -> created via simctl create
        var env1 = baseEnv
        env1["HARNESS_SLOT"] = "1"
        let out1 = try SlotEnv.evaluate(environment: env1).lines.joined(separator: "\n")
        #expect(out1.contains("export SIMULATOR=Timall-Slot-1"))
        #expect(out1.contains("UDID-CREATED-SLOT-1"))
        #expect(out1.contains("export UI_TEST_WORKERS="))
        let created = try String(contentsOf: createdLog, encoding: .utf8)
        #expect(created.contains("Timall-Slot-1|com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro|com.apple.CoreSimulator.SimRuntime.iOS-27-3"))

        // Slot 2 exists -> reused without calling simctl create again
        var env2 = baseEnv
        env2["HARNESS_SLOT"] = "2"
        let out2 = try SlotEnv.evaluate(environment: env2).lines.joined(separator: "\n")
        #expect(out2.contains("UDID-EXISTING-SLOT-2"))
        #expect(try String(contentsOf: createdLog, encoding: .utf8).components(separatedBy: "\n").filter { !$0.isEmpty }.count == 1)

        // Pinned UDID + auto workers scaling
        var pinned = baseEnv
        pinned["HARNESS_SLOT"] = "1"
        pinned["SIMULATOR_UDID"] = "UDID-CREATED-SLOT-1"
        var auto = pinned
        auto["UI_TEST_WORKERS"] = "1"
        auto["HARNESS_AUTO_UI_WORKERS"] = "1"
        auto["HARNESS_SLOTS"] = "1"
        #expect(try SlotEnv.evaluate(environment: auto).lines.joined(separator: "\n").contains("unset UI_TEST_WORKERS"))

        var devOwned = pinned
        devOwned["UI_TEST_WORKERS"] = "4"
        #expect(try SlotEnv.evaluate(environment: devOwned).lines.isEmpty)
    }
}
