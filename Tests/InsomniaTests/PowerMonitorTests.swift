import IOKit.ps
import XCTest
@testable import Insomnia

/// `PowerMonitor` with power source descriptions built by hand and an
/// injected reader. Nothing here changes power state.
@MainActor
final class PowerMonitorTests: XCTestCase {
    private func battery(current: Int? = 50, max: Int? = 100, state: String = kIOPSBatteryPowerValue, charging: Bool = false) -> [String: Any] {
        var d: [String: Any] = [
            kIOPSTypeKey: kIOPSInternalBatteryType,
            kIOPSPowerSourceStateKey: state,
            kIOPSIsChargingKey: charging,
        ]
        if let current { d[kIOPSCurrentCapacityKey] = current }
        if let max { d[kIOPSMaxCapacityKey] = max }
        return d
    }

    /// `classify` with the registry probes fixed. `external` is what the
    /// AppleSmartBattery driver says about the charger, nil when unreadable.
    private func classify(_ sources: [[String: Any]]?, service: Bool, external: Bool? = nil) -> (battery: BatteryStatus, charging: Bool) {
        PowerMonitor.classify(sources: sources, hasBatteryService: { service }, externalPowerConnected: { external })
    }

    // MARK: classify: no battery vs. battery present but unreadable

    func testReadableBatteryIsAPercent() {
        let r = PowerMonitor.classify(
            sources: [battery(current: 42, max: 100)],
            hasBatteryService: { XCTFail("service checked with an entry present"); return true },
            externalPowerConnected: { XCTFail("charger probed with an entry present"); return true }
        )
        XCTAssertEqual(r.battery, .percent(42))
        XCTAssertFalse(r.charging)
        XCTAssertTrue(classify([battery(state: kIOPSACPowerValue)], service: true).charging)
        XCTAssertTrue(classify([battery(charging: true)], service: true).charging)
    }

    func testEmptyListIsNoBatteryOnADesktop() {
        let r = PowerMonitor.classify(
            sources: [],
            hasBatteryService: { false },
            externalPowerConnected: { XCTFail("charger probed on a desktop"); return true }
        )
        XCTAssertEqual(r.battery, .none)
        XCTAssertFalse(r.charging)
    }

    func testEmptyListWithABatteryServiceIsUnreadable() {
        XCTAssertEqual(classify([], service: true).battery, .unreadable(misses: 1))
    }

    func testUnavailableListFollowsTheBatteryService() {
        XCTAssertEqual(classify(nil, service: true).battery, .unreadable(misses: 1))
        XCTAssertEqual(classify(nil, service: false).battery, .none)
    }

    /// Greptile caught this: a laptop on a charger whose list is unreadable
    /// or has no battery entry was reported as on battery, so the two-miss
    /// rule ended its session. The charger state comes from the driver's
    /// `ExternalConnected` instead. When that is unreadable too the laptop
    /// is taken to be on battery, so the session ends rather than running
    /// with no floor on a battery that may be draining.
    func testUnreadableListTakesTheChargerFromTheDriver() {
        XCTAssertEqual(classify(nil, service: true, external: true).battery, .unreadable(misses: 1))
        XCTAssertTrue(classify(nil, service: true, external: true).charging)
        XCTAssertTrue(classify([], service: true, external: true).charging)
        XCTAssertFalse(classify(nil, service: true, external: false).charging)
        XCTAssertFalse(classify([], service: true, external: false).charging)
        XCTAssertFalse(classify(nil, service: true, external: nil).charging, "unknown charger state must fail closed")
    }

    /// An entry without a usable capacity is unreadable even though the
    /// power source state is known; charging still comes from the entry.
    func testEntryWithoutCapacityIsUnreadableButKeepsCharging() {
        let noCurrent = classify([battery(current: nil, state: kIOPSACPowerValue)], service: false)
        XCTAssertEqual(noCurrent.battery, .unreadable(misses: 1))
        XCTAssertTrue(noCurrent.charging)
        XCTAssertEqual(classify([battery(max: 0)], service: false).battery, .unreadable(misses: 1))
    }

    func testInvalidBatteryCapacityDoesNotProduceAnImpossiblePercentage() {
        for capacity in [-1, 101, Int.max] {
            XCTAssertEqual(classify([battery(current: capacity)], service: true).battery, .unreadable(misses: 1))
        }
    }

    func testOtherPowerSourcesAreIgnored() {
        let ups: [String: Any] = [kIOPSTypeKey: kIOPSUPSType, kIOPSCurrentCapacityKey: 90, kIOPSMaxCapacityKey: 100]
        XCTAssertEqual(classify([ups], service: false).battery, .none)
        XCTAssertEqual(classify([ups, battery(current: 70)], service: false).battery, .percent(70))
    }

    // MARK: consecutive misses and the recheck

    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var _next: (battery: BatteryStatus, charging: Bool) = (.unreadable(misses: 1), false)
        private var _count = 0
        var next: (battery: BatteryStatus, charging: Bool) {
            get { lock.withLock { _next } }
            set { lock.withLock { _next = newValue } }
        }
        var count: Int { lock.withLock { _count } }
        func read() -> (battery: BatteryStatus, charging: Bool) {
            lock.withLock { _count += 1; return _next }
        }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), what)
    }

    /// The menu's refresh never counts a miss: the count only moves on the
    /// event path, where the floor rules see it. A readable read still
    /// replaces the state, and a miss after it starts the count over.
    func testMenuRefreshKeepsTheMissCountWhereItIs() {
        let reads = Reads()
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .seconds(3600))
        XCTAssertEqual(monitor.battery, .none)
        monitor.refreshBattery()
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1))
        XCTAssertNil(monitor.percent)
        monitor.refreshBattery()
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1), "the menu counted a miss")
        reads.next = (.percent(55), true)
        monitor.refreshBattery()
        XCTAssertEqual(monitor.battery, .percent(55))
        XCTAssertEqual(monitor.percent, 55)
        XCTAssertTrue(monitor.isCharging)
        reads.next = (.unreadable(misses: 1), false)
        monitor.refreshBattery()
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1), "misses carried over a readable read")
        XCTAssertFalse(monitor.isCharging)
    }

    /// Greptile caught this: the menu's refresh moved the count to two on
    /// its own, and the recheck then saw two become two, so the floor rules
    /// never ran. A menu opened during the first miss leaves the count at
    /// one; the recheck makes it two and reports the change.
    func testMenuRefreshDuringAMissDoesNotHideTheSecondMissFromTheFloorRules() async {
        let reads = Reads()
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .milliseconds(50))
        var changes = 0
        monitor.onChange = { changes += 1 }

        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1))
        monitor.refreshBattery()
        monitor.refreshBattery()
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1), "the menu counted a miss")
        XCTAssertEqual(changes, 0)

        await waitUntil("second miss never reported") { monitor.battery == .unreadable(misses: 2) }
        XCTAssertEqual(changes, 1, "the move to two misses was not reported")
    }

    /// A battery that turns unreadable between IOKit events, seen first by
    /// the menu, still gets its recheck, so the second miss is reached.
    func testMenuRefreshStartsTheRecheckWhenTheBatteryTurnsUnreadable() async {
        let reads = Reads()
        reads.next = (.percent(80), false)
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .milliseconds(50))
        var changes = 0
        monitor.onChange = { changes += 1 }

        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.battery, .percent(80))
        reads.next = (.unreadable(misses: 1), false)
        monitor.refreshBattery()
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1))

        await waitUntil("second miss never reported") { monitor.battery == .unreadable(misses: 2) }
        XCTAssertEqual(changes, 1)
    }

    /// IOKit sends no event for a read that keeps failing. While started
    /// and unreadable, the monitor re-reads on its own and reports the
    /// second miss as a change; the count is capped there, so a battery
    /// that stays unreadable is not a change on every re-read; once
    /// readable again it stops re-reading.
    func testUnreadableBatteryIsRecheckedWhileStarted() async {
        let reads = Reads()
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .milliseconds(50),
                                   makeSource: { _ in silentPowerSource() })
        var changes = 0
        monitor.onChange = { changes += 1 }

        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1))
        XCTAssertEqual(reads.count, 1)

        await waitUntil("second miss never reported") { monitor.battery == .unreadable(misses: 2) }
        XCTAssertEqual(changes, 1)
        let atTwo = reads.count
        await waitUntil("no re-read at two misses") { reads.count >= atTwo + 2 }
        XCTAssertEqual(monitor.battery, .unreadable(misses: 2))
        XCTAssertEqual(changes, 1, "a capped count was reported as a change")

        reads.next = (.percent(80), false)
        await waitUntil("recovery never seen") { monitor.battery == .percent(80) }
        XCTAssertEqual(changes, 2)
        let after = reads.count
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reads.count, after, "still re-reading a readable battery")
    }

    func testUnavailableNotificationSourceRechecksBatteryUntilRegistered() async {
        let reads = Reads()
        reads.next = (.percent(75), true)
        var registrations = 0
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .milliseconds(40), makeSource: { _ in
            registrations += 1
            guard registrations >= 3 else { return nil }
            return silentPowerSource()
        })
        var changes: [BatteryStatus] = []
        monitor.onChange = { [weak monitor] in changes.append(monitor?.battery ?? .none) }
        monitor.start()
        defer { monitor.stop() }
        reads.next = (.percent(3), false)
        await waitUntil("notification subscription did not recover") { registrations >= 3 }
        XCTAssertEqual(changes, [.percent(3)])
        XCTAssertFalse(monitor.isCharging)
        let count = reads.count
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(reads.count, count)
        XCTAssertEqual(registrations, 3)
    }

    func testPreviouslySeenBatteryCannotTurnIntoADesktopOnIOFailure() async {
        let reads = Reads()
        reads.next = (.percent(75), false)
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .milliseconds(40))
        monitor.refreshBattery()
        reads.next = (.none, false)
        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1))
        await waitUntil("missed the second read") { monitor.battery == .unreadable(misses: 2) }
        reads.next = (.percent(75), false)
        await waitUntil("battery did not recover") { monitor.battery == .percent(75) }
    }

    /// Misses before a stop are not consecutive with the next start.
    func testStartBeginsAFreshCount() async {
        let reads = Reads()
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .milliseconds(50))
        monitor.start()
        await waitUntil("second miss never reported") { monitor.battery == .unreadable(misses: 2) }
        monitor.stop()
        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1))
    }

    func testStopCancelsTheRecheck() async {
        let reads = Reads()
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .milliseconds(50))
        monitor.start()
        monitor.stop()
        let after = reads.count
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reads.count, after, "re-read after stop")
        // Not started: a refresh schedules nothing.
        monitor.refreshBattery()
        let again = reads.count
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reads.count, again)
    }

    func testSessionRecheckPublishesOneSnapshotAndDeduplicatesLateNotifications() async {
        let reads = Reads()
        reads.next = (.percent(80), true)
        var thermal = ProcessInfo.ThermalState.nominal
        var thermalReads = 0
        let monitor = PowerMonitor(reader: { reads.read() }, thermalReader: {
            thermalReads += 1
            return thermal
        }, makeSource: { _ in silentPowerSource() })
        var changes: [ProcessInfo.ThermalState] = []
        monitor.onChange = { [weak monitor] in
            guard let monitor else { return }
            XCTAssertEqual(monitor.battery, .percent(35))
            XCTAssertFalse(monitor.isCharging)
            changes.append(monitor.thermalState)
        }
        monitor.start()
        defer { monitor.stop() }

        reads.next = (.percent(35), false)
        thermal = .serious
        XCTAssertTrue(monitor.refreshBatteryNotifyingIfChanged(includingThermal: true))
        XCTAssertEqual(changes, [.serious])
        XCTAssertFalse(monitor.refreshBatteryNotifyingIfChanged(includingThermal: true))
        monitor.handleBattery()
        let before = thermalReads
        NotificationCenter.default.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        await waitUntil("late notification did not reach the monitor") { thermalReads > before }
        XCTAssertEqual(changes, [.serious])

        // A new notification still takes effect immediately, before any tick.
        thermal = .critical
        NotificationCenter.default.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        await waitUntil("missed thermal notification") { monitor.thermalState == .critical }
        XCTAssertFalse(monitor.refreshBatteryNotifyingIfChanged(includingThermal: true))
        XCTAssertEqual(changes, [.serious, .critical])
    }

    /// The menu's change-aware read reports a battery or charger move once,
    /// synchronously, without counting a miss. The later IOKit event that
    /// sees the same state has nothing left to report.
    func testRefreshBatteryNotifyingIfChangedReportsTheMoveOnce() {
        let reads = Reads()
        reads.next = (.percent(80), false)
        let monitor = PowerMonitor(reader: { reads.read() }, recheckDelay: .seconds(3600))
        var changes = 0
        monitor.onChange = { changes += 1 }

        monitor.start()
        defer { monitor.stop() }
        XCTAssertEqual(changes, 0)
        XCTAssertFalse(monitor.refreshBatteryNotifyingIfChanged())
        XCTAssertEqual(changes, 0)

        reads.next = (.percent(35), false)
        XCTAssertTrue(monitor.refreshBatteryNotifyingIfChanged())
        XCTAssertEqual(monitor.battery, .percent(35))
        XCTAssertEqual(changes, 1)
        monitor.handleBattery()
        XCTAssertEqual(changes, 1, "the IOKit event repeated the menu change")

        reads.next = (.percent(35), true)
        XCTAssertTrue(monitor.refreshBatteryNotifyingIfChanged())
        XCTAssertTrue(monitor.isCharging)
        XCTAssertEqual(changes, 2, "a charger change was not reported")
        monitor.handleBattery()
        XCTAssertEqual(changes, 2)

        reads.next = (.unreadable(misses: 1), false)
        XCTAssertTrue(monitor.refreshBatteryNotifyingIfChanged())
        XCTAssertEqual(monitor.battery, .unreadable(misses: 1), "the menu counted a miss")
        XCTAssertEqual(changes, 3)
        XCTAssertFalse(monitor.refreshBatteryNotifyingIfChanged())
        XCTAssertEqual(changes, 3)
    }
}
