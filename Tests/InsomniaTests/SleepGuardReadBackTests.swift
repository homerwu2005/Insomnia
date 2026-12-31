import XCTest
@testable import Insomnia

/// `pmset -a disablesleep 1` exiting 0 does not prove that sleep is disabled:
/// another process can put SleepDisabled back to 0 a moment later, as a
/// keep-awake LaunchDaemon did every 2 s on one Mac. `sudo` and `pmset` are tiny `/bin/sh` scripts in a
/// private temp dir that record their calls, so nothing here runs sudo or
/// pmset or changes a power setting.
final class SleepGuardReadBackTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("insomnia-readback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func file(_ name: String) -> String { dir.appendingPathComponent(name).path }

    private func script(_ name: String, _ body: String) throws -> String {
        let path = file(name)
        try TestScripts.write("#!/bin/sh\n\(body)\n", to: URL(fileURLWithPath: path))
        return path
    }

    private static func append(_ text: String, to path: String) throws {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// A restore can see 1 before its read-only retry. A disable reads
    /// the configured result immediately. Record any wait along with the calls.
    private func fakeGuard(reading output: String, status: Int32 = 0, restoring: Bool = false) throws -> PmsetSleepGuard {
        let calls = file("calls")
        let retry = file("retry")
        try output.write(toFile: file("after"), atomically: true, encoding: .utf8)
        let sudo = try script("sudo", "printf 'sudo %s\\n' \"$*\" >> '\(calls)'")
        let pmset = try script("pmset", """
        printf 'pmset %s\\n' "$*" >> '\(calls)'
        if [ \(restoring ? 1 : 0) = 0 ] || [ -e '\(retry)' ]; then
            cat '\(file("after"))' >&\(status == 0 ? 1 : 2)
            exit \(status)
        fi
        printf 'System-wide power settings:\\n SleepDisabled\\t\\t1\\n'
        """)
        return PmsetSleepGuard(sudo: sudo, pmset: pmset, timeout: 5, stopGrace: 1, restoreRetryWait: { seconds in
            try Self.append("wait \(seconds)\n", to: calls)
            FileManager.default.createFile(atPath: retry, contents: nil)
        })
    }

    private func sleepDisabled(_ value: String) -> String {
        "System-wide power settings:\n SleepDisabled\t\t\(value)\n"
    }

    private func calls() throws -> [String] {
        try String(contentsOfFile: file("calls"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    private var expectedCalls: [String] {
        ["sudo -n \(file("pmset")) -a disablesleep 1", "pmset -g"]
    }

    private func disableSleep(_ sleepGuard: PmsetSleepGuard, disabled: Bool = true) async throws {
        let lock = RecoveryLock(url: dir.appendingPathComponent(".recovery.lock"))
        let handle = try XCTUnwrap(try lock.tryAcquire())
        defer { handle.release() }
        try await RecoveryLock.$held.withValue(handle) {
            if disabled { return try await sleepGuard.disableSleep() }
            try await sleepGuard.writeSleepRestore()
            try await sleepGuard.verifySleepRestored()
        }
    }

    func testLowPowerModeChangesOnlyTheBatteryProfileInBothDirections() async throws {
        let guardUnderTest = try fakeGuard(reading: "Battery Power:\n lowpowermode 0\nAC Power:\n lowpowermode 1\n")
        let lock = RecoveryLock(url: dir.appendingPathComponent(".recovery.lock"))
        let handle = try XCTUnwrap(try lock.tryAcquire())
        defer { handle.release() }
        try await RecoveryLock.$held.withValue(handle) {
            let enabled = try await guardUnderTest.isLowPowerModeOn()
            XCTAssertFalse(enabled)
            try await guardUnderTest.setLowPowerMode(true)
            try await guardUnderTest.setLowPowerMode(false)
        }
        XCTAssertEqual(try calls(), [
            "pmset -g custom",
            "sudo -n \(file("pmset")) -b lowpowermode 1",
            "sudo -n \(file("pmset")) -b lowpowermode 0"
        ])
    }

    func testImmediateZeroRejectsStart() async throws {
        let sleepGuard = try fakeGuard(reading: sleepDisabled("0"))
        do {
            try await disableSleep(sleepGuard)
            XCTFail("a disable that was put back returned")
        } catch let error as SleepDisableRevertedError {
            XCTAssertEqual(error.localizedDescription, "SleepDisabled read 0 immediately after `pmset -a disablesleep 1`. Another process may be resetting it, so closing the lid would still sleep this Mac.")
        }
        XCTAssertEqual(try calls(), expectedCalls)
    }

    func testRestoreChecksForExplicitZeroWithoutRepeatingWrite() async throws {
        let guardUnderTest = try fakeGuard(reading: sleepDisabled("0"), restoring: true)
        try await disableSleep(guardUnderTest, disabled: false)
        XCTAssertEqual(try calls().dropFirst(), ["pmset -g", "wait 0.25", "pmset -g"])
    }

    func testPollingThrowsForUnreadableSleepState() async throws {
        let pmset = try script("pmset", "echo 'SleepDisabled unknown'")
        do {
            _ = try await PmsetSleepGuard(pmset: pmset).isSleepDisabled()
            XCTFail("unknown sleep setting must not count as zero")
        } catch is SleepGuardError {}
    }

    func testRestoreRejectsUnknownState() async throws {
        let guardUnderTest = try fakeGuard(reading: "unknown", restoring: true)
        do {
            try await disableSleep(guardUnderTest, disabled: false)
            XCTFail("unverified restore")
        } catch is SleepRestoreUnconfirmed {}
    }

    func testDisableThatHoldsReturnsAfterReadingItBack() async throws {
        let sleepGuard = try fakeGuard(reading: sleepDisabled("1"))
        try await disableSleep(sleepGuard)
        XCTAssertEqual(try calls(), expectedCalls)
    }

    /// Output with no SleepDisabled 0 or 1 is not proof that the bit was put
    /// back. The disable still throws, but says the read failed.
    func testUnreadableReadBackIsAReadErrorNotARevert() async throws {
        for output in ["System-wide power settings:\n standby 1\n", "", sleepDisabled("2")] {
            try? FileManager.default.removeItem(atPath: file("calls"))
            let sleepGuard = try fakeGuard(reading: output)
            do {
                try await disableSleep(sleepGuard)
                XCTFail("an unreadable read back returned for \(output.debugDescription)")
            } catch let error as SleepGuardError {
                XCTAssertEqual(error.localizedDescription, "`pmset -g` failed with status 0: no SleepDisabled line reading 0 or 1, so `pmset -a disablesleep 1` could not be read back")
            }
            XCTAssertEqual(try calls(), expectedCalls)
        }
    }

    func testFailedReadBackThrowsPmsetsError() async throws {
        let sleepGuard = try fakeGuard(reading: "pmset: cannot read settings\n", status: 3)
        do {
            try await disableSleep(sleepGuard)
            XCTFail("a failed read back returned")
        } catch let error as SleepGuardError {
            XCTAssertEqual(error.localizedDescription, "Power command failed (status 3).")
        }
        XCTAssertEqual(try calls(), expectedCalls)
    }
}
